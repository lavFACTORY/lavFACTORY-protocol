// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {LiquidAccountVault} from "../src/LiquidAccountVault.sol";
import {MockERC20, TaxHookToken, BlockERC20} from "./Mocks.sol";
import {VaultBase} from "./Invariants.t.sol";

contract VaultFuzz is VaultBase {
    address internal constant DEAD = 0x000000000000000000000000000000000000dEaD;

    function setUp() public { _setUpBase(); }

    // ---- full exit converges to zero ----
    function testFuzz_fullExit_convergesToZero(uint8 nRaw, uint256 seed) public {
        uint256 n = bound(nRaw, 1, 10);
        address[] memory who = new address[](n);
        uint256[] memory id = new uint256[](n);
        uint256 stakeIn;
        uint256 yieldIn;
        uint256 events;

        for (uint256 i; i < n; i++) {
            who[i] = makeAddr(string(abi.encodePacked("u", vm.toString(i))));
            uint256 amt = bound(uint256(keccak256(abi.encode(seed, "a", i))), 1e6, 1e24);
            stake.mint(who[i], amt);
            vm.startPrank(who[i]);
            stake.approve(address(v), amt);
            try v.deposit(amt) returns (uint256 t) {
                id[i] = t;
                stakeIn += amt;
            } catch {}
            vm.stopPrank();

            uint256 tx_ = bound(uint256(keccak256(abi.encode(seed, "t", i))), 0, 1e22);
            _tax(tx_);
            stakeIn += tx_;
            uint256 y = bound(uint256(keccak256(abi.encode(seed, "y", i))), 0, 1e12);
            _yield(y);
            yieldIn += y;
            events++;
        }

        // random exit order (Fisher-Yates)
        uint256[] memory order = new uint256[](n);
        for (uint256 i; i < n; i++) order[i] = i;
        for (uint256 i = n; i > 1; i--) {
            uint256 j = uint256(keccak256(abi.encode(seed, "o", i))) % i;
            (order[i - 1], order[j]) = (order[j], order[i - 1]);
        }

        uint256 bodyPaid;
        uint256 burned;
        uint256 yieldPaid;
        for (uint256 k; k < n; k++) {
            uint256 t = id[order[k]];
            if (t == 0) continue;
            vm.prank(who[order[k]]);
            (uint256 b, uint256 yp) = v.ragequit(t);
            bodyPaid += b;
            yieldPaid += yp;
            events++;
        }
        burned = stake.balanceOf(DEAD);

        assertEq(v.totalShares(), 0, "shares");
        assertEq(v.totalBody(), 0, "body");
        assertEq(stake.balanceOf(address(v)), 0, "stake left in vault");
        assertEq(stakeIn, bodyPaid + burned + stake.balanceOf(treasury) + stake.balanceOf(creator), "stake conservation");
        assertEq(v.totalBurned(), burned);
        // yield: every position is closed, so nothing is claimable any more. What is left is the staker
        // pool that never finished streaming (the clock freezes when the vault empties) plus rounding dust.
        uint256 leftover = usdc.balanceOf(address(v));
        assertEq(leftover, v.accountedYieldBalance(), "leftover is exactly the unclaimable pool");
        assertLe(v.unstreamedYield(), leftover + events + n, "the frozen part fits in the leftover");
        assertEq(yieldIn, leftover + yieldPaid + usdc.balanceOf(treasury) + usdc.balanceOf(creator), "yield conservation");

        // the vault is reusable and starts clean
        uint256 again = 1e18;
        uint256 t2 = _dep(makeAddr("again"), again);
        (uint256 s2,,,,) = v.positionOf(t2);
        assertEq(s2, again, "fresh 1:1 shares after empty");
        assertEq(v.totalBody(), again);
    }

    // ---- yield through syncYield at different life-cycle moments ----
    function testFuzz_yield_lifecycle_split(uint256 a, uint256 b, uint256 y0, uint256 y1, uint256 y2) public {
        a = bound(a, 1e9, 1e24);
        b = bound(b, 1e9, 1e24);
        y0 = bound(y0, 1e3, 1e15);
        y1 = bound(y1, 1e3, 1e15);
        y2 = bound(y2, 1e3, 1e15);

        // (0) yield that arrives before the first deposit is not swept to the owner: 10% goes to the
        //     treasury, 90% stays in the vault as the staker pool, and the stream clock is frozen until
        //     the first staker deposits (see _syncYieldInternal and docs/RISKS.md, frozen-stream capture)
        usdc.mint(address(v), y0);
        uint256 idA = _dep(makeAddr("A"), a); // the deposit syncs first
        assertEq(usdc.balanceOf(treasury), y0 / 10, "treasury early");
        assertEq(usdc.balanceOf(creator), 0, "owner receives no yield");
        assertEq(v.pendingYieldOf(idA), 0, "nothing has streamed yet at deposit time");
        assertEq(v.accountedYieldBalance(), y0 - y0 / 10, "pre-deposit yield stays in the staker pool");

        // (1) yield with only A in the vault; the stream releases over STREAM_DURATION = 24h, so warp it out
        _yield(y1);
        vm.warp(block.timestamp + 86_400 + 1);
        uint256 s0 = y0 - y0 / 10;
        uint256 s1 = y1 - y1 / 10;
        _near(v.pendingYieldOf(idA), s0 + s1, 2, "A holds the frozen y0 pool plus all of y1");
        assertEq(usdc.balanceOf(treasury), y0 / 10 + y1 / 10, "treasury after y1");

        // (2) B enters; yield y2 distributed pro-rata
        uint256 idB = _dep(makeAddr("B"), b);

        _yield(y2);
        vm.warp(block.timestamp + 86_400 + 1);
        uint256 s2 = y2 - y2 / 10;
        _near(v.pendingYieldOf(idA), s0 + s1 + _proRata(idA, idB, s2), 2, "A pro-rata");
        _near(v.pendingYieldOf(idB), _proRata(idB, idA, s2), 2, "B pro-rata");
        assertEq(usdc.balanceOf(treasury), y0 / 10 + y1 / 10 + y2 / 10, "treasury total");

        // (3) a direct transfer right before a deposit is synced FIRST (anti-snipe): the new depositor gets none of it
        uint256 y3 = 1e9;
        usdc.mint(address(v), y3);
        uint256 idC = _dep(makeAddr("C"), a);
        assertEq(v.pendingYieldOf(idC), 0, "sniper gets nothing from yield sent before its deposit");

        // (4) the sum of claimable never exceeds what the vault actually holds
        uint256 sum = v.pendingYieldOf(idA) + v.pendingYieldOf(idB) + v.pendingYieldOf(idC);
        assertLe(sum, usdc.balanceOf(address(v)));
        assertEq(v.accountedYieldBalance(), usdc.balanceOf(address(v)));

        // (5) exit of A pays its pending in full and leaves B's claim intact
        uint256 pb = v.pendingYieldOf(idB);
        vm.prank(makeAddr("A"));
        (, uint256 ya) = v.ragequit(idA);
        assertGt(ya, 0);
        assertEq(v.pendingYieldOf(idB), pb, "B untouched by A's exit");
    }

    function testFuzz_distributeYield_equalsSyncYield(uint256 amt) public {
        amt = bound(amt, 1e3, 1e15);
        _dep(makeAddr("A"), 1e18);
        uint256 snap = vm.snapshotState();

        _yield(amt);
        uint256 viaSync = v.accYieldPerShare();
        uint256 trSync = usdc.balanceOf(treasury);

        vm.revertToState(snap);
        usdc.mint(address(this), amt);
        usdc.approve(address(v), amt);
        v.distributeYield(amt);
        assertEq(v.accYieldPerShare(), viaSync);
        assertEq(usdc.balanceOf(treasury), trSync);
        assertEq(trSync, amt / 10);
    }

    // ---- NFT transfer keeps the claim with the token ----
    function testFuzz_transfer_pendingYieldMovesWithToken(uint256 amt, uint256 y1, uint256 y2) public {
        amt = bound(amt, 1e9, 1e24);
        y1 = bound(y1, 1e3, 1e15);
        y2 = bound(y2, 1e3, 1e15);
        address alice = makeAddr("alice");
        address bob = makeAddr("bob");
        uint256 id = _dep(alice, amt);

        _yield(y1);
        uint256 pendingAtTransfer = v.pendingYieldOf(id);
        assertGt(pendingAtTransfer, 0);

        vm.prank(alice);
        v.transferFrom(alice, bob, id);
        assertEq(v.pendingYieldOf(id), pendingAtTransfer, "pending travels with the NFT");

        _yield(y2);

        vm.prank(alice);
        vm.expectRevert("Not owner or approved");
        v.claimYield(id);

        vm.prank(bob);
        uint256 got = v.claimYield(id);
        _near(got, (y1 - y1 / 10) + (y2 - y2 / 10), 2, "new owner gets old + new yield");
        assertEq(usdc.balanceOf(bob), got);
        assertEq(usdc.balanceOf(alice), 0, "seller keeps nothing unclaimed");
        assertEq(v.pendingYieldOf(id), 0);
    }

    /// DOCUMENTED behaviour (not a bug): payout goes to msg.sender, so an approved operator is paid, not the holder.
    function test_documented_operatorClaimPaysOperator() public {
        address alice = makeAddr("alice");
        address op = makeAddr("operator");
        uint256 id = _dep(alice, 1e18);
        _yield(1e9);
        vm.prank(alice);
        v.approve(op, id);
        vm.prank(op);
        uint256 got = v.claimYield(id);
        assertEq(usdc.balanceOf(op), got);
        assertEq(usdc.balanceOf(alice), 0);
    }

    /// DOCUMENTED behaviour: ragequit keeps working if the yield payout fails, but the position's pending yield
    /// is forfeited (stays in the vault, accounted, not claimable by anyone).
    function test_documented_blockedHolder_ragequitPaysBody_butYieldIsForfeited() public {
        BlockERC20 bt = new BlockERC20();
        LiquidAccountVault vb = _deploy(stake, MockERC20(address(bt)));
        address alice = makeAddr("alice");
        stake.mint(alice, 1e18);
        vm.startPrank(alice);
        stake.approve(address(vb), 1e18);
        uint256 id = vb.deposit(1e18);
        vm.stopPrank();
        bt.mint(address(vb), 1e9);
        vb.syncYield();
        uint256 pend = vb.pendingYieldOf(id);
        assertGt(pend, 0);

        bt.setBlocked(alice, true);
        vm.prank(alice);
        (uint256 body, uint256 yp) = vb.ragequit(id);
        assertEq(body, 1e18 - (1e18 * 500) / 10_000, "body still paid 95%");
        assertEq(yp, 0, "yield payout failed -> reported as 0");
        assertEq(vb.totalShares(), 0);
        assertEq(vb.totalBody(), 0);
        assertEq(bt.balanceOf(address(vb)), pend, "forfeited yield remains in the vault");
    }

    // ---- first-depositor / inflation attempts ----
    function testFuzz_firstDepositor_cannotCaptureStrayStakeOrYield(uint256 strayStake, uint256 strayYield, uint256 amt)
        public
    {
        strayStake = bound(strayStake, 1, 1e30);
        strayYield = bound(strayYield, 1, 1e15);
        amt = bound(amt, 1, 1e24);

        stake.mint(address(v), strayStake);
        usdc.mint(address(v), strayYield);
        address attacker = makeAddr("attacker");
        uint256 id = _dep(attacker, amt);

        (uint256 shares,,,,) = v.positionOf(id);
        assertEq(shares, amt, "stray tokens did not inflate share price");
        assertEq(v.totalBody(), amt);
        assertEq(stake.balanceOf(address(v)), amt);
        assertEq(stake.balanceOf(treasury), strayStake / 10);
        assertEq(stake.balanceOf(creator), strayStake - strayStake / 10);
        assertEq(v.pendingYieldOf(id), 0);
    }

    function testFuzz_inflationAttack_victimNotRobbed_attackerNotProfiting(uint256 a, uint256 d, uint256 vAmt) public {
        a = bound(a, 1, 1e24);
        d = bound(d, 0, 1e30);
        vAmt = bound(vAmt, 1, 1e24);
        address attacker = makeAddr("attacker");
        address victim = makeAddr("victim");

        uint256 idA = _dep(attacker, a);
        _tax(d); // donation through the tax path: 10% to treasury, 90% to the (sole) body

        uint256 bodyBefore = v.totalBody();
        uint256 sharesBefore = v.totalShares();
        stake.mint(victim, vAmt);
        vm.startPrank(victim);
        stake.approve(address(v), vAmt);
        uint256 idV;
        bool ok;
        try v.deposit(vAmt) returns (uint256 t) { idV = t; ok = true; } catch {}
        vm.stopPrank();

        if (!ok) {
            // a reverted deposit loses nothing
            assertEq(stake.balanceOf(victim), vAmt, "reverted deposit must leave victim whole");
        } else {
            // worst-case rounding loss is bounded by the value of ONE share before the deposit
            uint256 oneShare = bodyBefore / sharesBefore + 1;
            uint256 vb = v.bodyOf(idV);
            assertGe(vb + oneShare, vAmt, "victim loss exceeds one share of rounding");
        }

        vm.prank(attacker);
        (uint256 payout,) = v.ragequit(idA);
        // attacker spent a (deposit) + d (donation); it must not come out ahead
        assertLe(payout, a + d, "attacker profited");
    }

    // ---- no admin switch can block exits or claims ----
    function test_noAdminPause_exitAndClaimAlwaysAvailable() public {
        address alice = makeAddr("alice");
        uint256 id = _dep(alice, 1e18);
        _yield(1e9);

        // the owner uses every admin power it has
        vm.startPrank(creator);
        v.setBaseURI("ipfs://x/");
        v.setDescriptor(address(this)); // a contract without tokenURI(address,uint256): must not matter
        v.transferOwnership(address(0xdead));
        vm.stopPrank();
        // ... and tokenURI still doesn't brick anything
        v.tokenURI(id);

        vm.startPrank(alice);
        uint256 c = v.claimYield(id);
        assertGt(c, 0);
        (uint256 body,) = v.ragequit(id);
        assertEq(body, 1e18 - (1e18 * 500) / 10_000);
        vm.stopPrank();
    }

    function test_noPauseFunctionsInAbi() public {
        // the ABI exposes no pause/unpause/setFee selectors
        bytes4[5] memory bad = [
            bytes4(keccak256("pause()")),
            bytes4(keccak256("unpause()")),
            bytes4(keccak256("setPaused(bool)")),
            bytes4(keccak256("setFee(uint256)")),
            bytes4(keccak256("setTreasury(address)"))
        ];
        for (uint256 i; i < bad.length; i++) {
            (bool ok,) = address(v).call(abi.encodeWithSelector(bad[i]));
            assertFalse(ok);
        }
    }
}
