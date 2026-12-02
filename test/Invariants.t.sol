// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {LiquidAccountVault} from "../src/LiquidAccountVault.sol";
import {MockERC20, BlockERC20, MockRegistry} from "./Mocks.sol";

address constant DEAD = 0x000000000000000000000000000000000000dEaD;

/// Shared deployment: 18-dec staking token, 6-dec yield token (USDC-like).
abstract contract VaultBase is Test {
    MockERC20 internal stake;
    MockERC20 internal usdc;
    LiquidAccountVault internal v;
    address internal treasury = makeAddr("treasury");
    address internal creator = makeAddr("creator");
    uint256 internal constant YIELD_FEE_BPS = 1_000; // YIELD_PROTOCOL_FEE_BPS in the v1.0.0 source (10%)

    function _deploy(MockERC20 st, MockERC20 yt) internal returns (LiquidAccountVault) {
        return new LiquidAccountVault(
            address(st), address(yt), "Vault", "LAV", creator, treasury, address(new MockRegistry()), address(0xBEEF)
        );
    }

    function _setUpBase() internal {
        stake = new MockERC20("Stake", "STK", 18);
        usdc = new MockERC20("USDC", "USDC", 6);
        v = _deploy(stake, usdc);
    }

    function _dep(address who, uint256 amt) internal returns (uint256 id) {
        stake.mint(who, amt);
        vm.startPrank(who);
        stake.approve(address(v), amt);
        id = v.deposit(amt);
        vm.stopPrank();
    }

    function _tax(uint256 amt) internal {
        stake.mint(address(v), amt);
        v.notifyTaxBody();
    }

    function _yield(uint256 amt) internal {
        usdc.mint(address(v), amt);
        v.syncYield();
    }

    function _near(uint256 a, uint256 b, uint256 tol, string memory m) internal pure {
        uint256 d = a > b ? a - b : b - a;
        require(d <= tol, m);
    }

    /// @dev `id`'s share of `amount` pro rata by current position shares. Kept out of the callers so
    ///      those functions hold fewer stack slots (stack too deep is a real limit without via_ir).
    function _proRata(uint256 id, uint256 other, uint256 amount) internal view returns (uint256) {
        (uint256 sId,,,,) = v.positionOf(id);
        (uint256 sOther,,,,) = v.positionOf(other);
        return (amount * sId) / (sId + sOther);
    }

    /// @dev uid=993(sbx_user1051) gid=990 groups=990's share of  pro rata by current position shares. Kept out of the callers so
    ///      those functions hold fewer stack slots (stack too deep is a real limit without via_ir).
    function _proRata(uint256 id, uint256 other, uint256 amount) internal view returns (uint256) {
        (uint256 sId,,,,) = v.positionOf(id);
        (uint256 sOther,,,,) = v.positionOf(other);
        return (amount * sId) / (sId + sOther);
    }
}

// ════════════════════════════════════════════════════════════════════════
// Stateful handler: random sequences of user actions + ghost accounting
// ════════════════════════════════════════════════════════════════════════
contract Handler is Test {
    LiquidAccountVault public v;
    MockERC20 public stake;
    MockERC20 public usdc;
    address public treasury;
    address public creator;
    address public keeper = address(0xCAFE);
    address[4] public actors;
    uint256[] public ids;

    // stake-token ghosts
    uint256 public gStakeIn; // deposits (received) + tax donated
    uint256 public gBodyPaid; // ragequit body payouts
    uint256 public gBurned;
    // yield-token ghosts
    uint256 public gYieldMinted;
    uint256 public gYieldPaid; // paid to users (claim + ragequit)
    uint256 public gYieldTreasury; // expected treasury balance
    // gYieldCreator is gone: the vault owner never receives yield, only the stake-token tax sweep
    uint256 public gUnsynced; // sent to the vault but not yet synced
    uint256 public gEvents; // rounding-dust budget: distributions + claims + exits
    uint256 public gRagequits;
    bool public mathBroken;

    constructor(LiquidAccountVault _v, MockERC20 _s, MockERC20 _y, address _t, address _c) {
        v = _v; stake = _s; usdc = _y; treasury = _t; creator = _c;
        for (uint256 i; i < 4; i++) actors[i] = makeAddr(string(abi.encodePacked("actor", vm.toString(i))));
    }

    // ----- helpers -----
    function idsLength() external view returns (uint256) { return ids.length; }

    function live(uint256 id) public view returns (bool) {
        try v.ownerOf(id) returns (address) { return true; } catch { return false; }
    }

    function _pick(uint256 seed) internal view returns (uint256) {
        uint256 n = ids.length;
        if (n == 0) return 0;
        for (uint256 i; i < n; i++) {
            uint256 id = ids[(seed + i) % n];
            if (live(id)) return id;
        }
        return 0;
    }

    /// Mirror what the vault does at the start of every state-changing call:
    /// classify unsynced yield by totalShares at that moment, then sync.
    function _sync() internal {
        uint256 u = gUnsynced;
        if (u > 0) {
            gUnsynced = 0;
            uint256 fee = (u * 1_000) / 10_000;
            gYieldTreasury += fee;
            // Yield that arrives while totalShares == 0 is not swept to the owner: 90% stays in the vault
            // as the staker pool and the stream clock stays frozen (see _syncYieldInternal).
            gEvents++;
        }
        v.syncYield();
    }

    // ----- actions -----
    function deposit(uint256 seed, uint256 amt) external {
        amt = bound(amt, 1, 1e24);
        address a = actors[seed % 4];
        _sync();
        stake.mint(a, amt);
        vm.startPrank(a);
        stake.approve(address(v), amt);
        try v.deposit(amt) returns (uint256 id) {
            ids.push(id);
            gStakeIn += amt;
        } catch {
            // e.g. "Zero shares minted" for dust deposits into a high-value share: tokens stay with the actor
        }
        vm.stopPrank();
    }

    function tax(uint256 amt) external {
        amt = bound(amt, 0, 1e23);
        _sync();
        stake.mint(address(v), amt);
        gStakeIn += amt;
        v.notifyTaxBody();
    }

    function taxViaReceive(uint256 amt) external {
        amt = bound(amt, 1, 1e23);
        _sync();
        stake.mint(keeper, amt);
        gStakeIn += amt;
        vm.startPrank(keeper);
        stake.approve(address(v), amt);
        v.receiveTaxBody(amt);
        vm.stopPrank();
    }

    function directYield(uint256 amt, bool doSync) external {
        amt = bound(amt, 0, 1e12);
        usdc.mint(address(v), amt);
        gYieldMinted += amt;
        gUnsynced += amt;
        if (doSync) _sync();
    }

    function distribute(uint256 amt) external {
        if (v.totalShares() == 0) return;
        amt = bound(amt, 1, 1e12);
        _sync();
        usdc.mint(keeper, amt);
        gYieldMinted += amt;
        vm.startPrank(keeper);
        usdc.approve(address(v), amt);
        v.distributeYield(amt);
        vm.stopPrank();
        gYieldTreasury += (amt * 1_000) / 10_000;
        gEvents++;
    }

    function claim(uint256 seed) external {
        uint256 id = _pick(seed);
        if (id == 0) return;
        _sync();
        vm.prank(v.ownerOf(id));
        gYieldPaid += v.claimYield(id);
        gEvents++;
    }

    function ragequit(uint256 seed) external {
        uint256 id = _pick(seed);
        if (id == 0) return;
        _sync();
        address o = v.ownerOf(id);
        (uint256 shares,,,,) = v.positionOf(id);
        uint256 gross = (shares * v.totalBody()) / v.totalShares();
        uint256 burnBefore = stake.balanceOf(DEAD);
        uint256 ownerBefore = stake.balanceOf(o);
        vm.prank(o);
        (uint256 bodyPayout, uint256 yieldPayout) = v.ragequit(id);
        uint256 burned = stake.balanceOf(DEAD) - burnBefore;
        // 95/5 with burn, exact: burn = floor(gross * 5%), payout = gross - burn
        if (burned != (gross * 500) / 10_000) mathBroken = true;
        if (bodyPayout + burned != gross) mathBroken = true;
        if (stake.balanceOf(o) - ownerBefore != bodyPayout) mathBroken = true;
        gBodyPaid += bodyPayout;
        gBurned += burned;
        gYieldPaid += yieldPayout;
        gEvents++;
        gRagequits++;
    }

    function transferNft(uint256 seed, uint256 toSeed) external {
        uint256 id = _pick(seed);
        if (id == 0) return;
        address o = v.ownerOf(id);
        address to = actors[toSeed % 4];
        if (to == o) return;
        vm.prank(o);
        v.transferFrom(o, to, id);
    }

    /// Everybody leaves: after this the vault must be (almost) empty.
    function exitAll() external {
        uint256 n = ids.length;
        for (uint256 i; i < n; i++) {
            uint256 id = ids[i];
            if (!live(id)) continue;
            _sync();
            address o = v.ownerOf(id);
            (uint256 shares,,,,) = v.positionOf(id);
            uint256 gross = (shares * v.totalBody()) / v.totalShares();
            uint256 burnBefore = stake.balanceOf(DEAD);
            vm.prank(o);
            (uint256 bodyPayout, uint256 yieldPayout) = v.ragequit(id);
            uint256 burned = stake.balanceOf(DEAD) - burnBefore;
            if (burned != (gross * 500) / 10_000 || bodyPayout + burned != gross) mathBroken = true;
            gBodyPaid += bodyPayout;
            gBurned += burned;
            gYieldPaid += yieldPayout;
            gEvents++;
            gRagequits++;
        }
    }
}

contract VaultInvariants is VaultBase {
    Handler internal h;

    function setUp() public {
        _setUpBase();
        h = new Handler(v, stake, usdc, treasury, creator);
        targetContract(address(h));
        bytes4[] memory sel = new bytes4[](9);
        sel[0] = h.deposit.selector;
        sel[1] = h.tax.selector;
        sel[2] = h.taxViaReceive.selector;
        sel[3] = h.directYield.selector;
        sel[4] = h.distribute.selector;
        sel[5] = h.claim.selector;
        sel[6] = h.ragequit.selector;
        sel[7] = h.transferNft.selector;
        sel[8] = h.exitAll.selector;
        targetSelector(FuzzSelector({addr: address(h), selectors: sel}));
    }

    function _liveSums() internal view returns (uint256 sumShares, uint256 sumBody, uint256 sumPending, uint256 n) {
        uint256 len = h.idsLength();
        for (uint256 i; i < len; i++) {
            uint256 id = h.ids(i);
            if (!h.live(id)) continue;
            (uint256 s,,,,) = v.positionOf(id);
            sumShares += s;
            sumBody += v.bodyOf(id);
            sumPending += v.pendingYieldOf(id);
            n++;
        }
    }

    // I1  stake-token solvency: the vault holds exactly the pooled body
    function invariant_I1_vaultStakeBalanceEqualsTotalBody() public view {
        assertEq(stake.balanceOf(address(v)), v.totalBody());
    }

    // I2  convergence: shares == 0  <=>  body == 0 (no orphaned body after the last exit)
    function invariant_I2_zeroSharesIffZeroBody() public view {
        assertEq(v.totalShares() == 0, v.totalBody() == 0);
    }

    // I3  Σ position shares == totalShares ; Σ position body ≤ totalBody, rounding dust ≤ #live positions
    function invariant_I3_sharesAndBodyAddUp() public view {
        (uint256 ss, uint256 sb,, uint256 n) = _liveSums();
        assertEq(ss, v.totalShares());
        assertLe(sb, v.totalBody());
        assertLe(v.totalBody() - sb, n);
    }

    // I4  95/5 exit math is exact on every exit, burn address balance == Σ burns == vault.totalBurned()
    function invariant_I4_ragequitIs95_5_withBurn() public view {
        assertFalse(h.mathBroken());
        assertEq(stake.balanceOf(DEAD), h.gBurned());
        assertEq(v.totalBurned(), h.gBurned());
    }

    // I5  stake-token conservation: everything that went in is in the vault, treasury, creator, burned or paid out
    function invariant_I5_stakeConservation() public view {
        assertEq(
            h.gStakeIn(),
            stake.balanceOf(address(v)) + stake.balanceOf(treasury) + stake.balanceOf(creator) + h.gBurned()
                + h.gBodyPaid()
        );
    }

    // I6  yield-token conservation (nothing created or lost)
    function invariant_I6_yieldConservation() public view {
        assertEq(
            h.gYieldMinted(),
            usdc.balanceOf(address(v)) + usdc.balanceOf(treasury) + usdc.balanceOf(creator) + h.gYieldPaid()
        );
    }

    // I7  treasury gets exactly floor(10%) of every synced/distributed amount; the owner gets no yield at all
    function invariant_I7_yieldFeeSplit() public view {
        assertEq(usdc.balanceOf(treasury), h.gYieldTreasury());
        assertEq(usdc.balanceOf(creator), 0, "yield never goes to the vault owner");
        assertEq(v.protocolYieldOwed(), 0); // token never blocks in this suite
    }

    // I8  syncYield bookkeeping: unsynced == balance - accounted ; accounted covers every pending claim; dust is bounded
    function invariant_I8_yieldAccounting() public view {
        uint256 bal = usdc.balanceOf(address(v));
        uint256 acc = v.accountedYieldBalance();
        assertGe(bal, acc);
        assertEq(bal - acc, h.gUnsynced());
        (,, uint256 sumPending, uint256 n) = _liveSums();
        assertLe(sumPending, acc, "pending exceeds accounted");
        // one unit of dust per distribution/claim/exit event and per live position: pendingYieldOf floors
        // the division by yieldScale, and each floor leaves less than one token unit behind
        assertLe(acc - sumPending, h.gEvents() + n + 1, "unclaimable dust above rounding budget");
    }
}

// ════════════════════════════════════════════════════════════════════════
// Directed fuzz scenarios
// ════════════════════════════════════════════════════════════════════════
