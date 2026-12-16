// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {LavAdapterPnsV3Eth, IPnsFactoryV3, IPnsFeeEscrowNativeV3, PnsLaunchV3, PnsFeePolicyV3, ILavVault, ILavFactory, IWETH, IERC20} from "../src/adapters/LavAdapterPnsV3Eth.sol";

contract MockWETH is IWETH, IERC20 {
    mapping(address => uint256) public override balanceOf;
    uint8 public constant override decimals = 18;

    function deposit() external payable override {
        balanceOf[msg.sender] += msg.value;
    }

    function transfer(address to, uint256 amount) external override returns (bool) {
        require(balanceOf[msg.sender] >= amount, "low bal");
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }
}

contract MockFeeEscrowV3 is IPnsFeeEscrowNativeV3 {
    mapping(address => uint256) public balances;

    function fund(address recipient, uint256 amount) external payable {
        balances[recipient] += amount;
    }

    function balanceOf(address recipient) external view override returns (uint256) {
        return balances[recipient];
    }

    function claim(uint256 amount) external override returns (uint256) {
        uint256 avail = balances[msg.sender];
        uint256 payout = amount > avail ? avail : amount;
        balances[msg.sender] -= payout;
        (bool ok, ) = msg.sender.call{value: payout}("");
        require(ok, "claim failed");
        return payout;
    }
}

contract MockFactoryV3 is IPnsFactoryV3 {
    address public immutable override feeEscrow;
    mapping(address => PnsLaunchV3) public launches;
    mapping(address => PnsFeePolicyV3) public policies;

    constructor(address _escrow) {
        feeEscrow = _escrow;
    }

    function setLaunch(address token, PnsLaunchV3 memory launch, PnsFeePolicyV3 memory policy) external {
        launches[token] = launch;
        policies[token] = policy;
    }

    function getLaunchedToken(address token) external view override returns (PnsLaunchV3 memory) {
        return launches[token];
    }

    function getLaunchFeePolicy(address token) external view override returns (PnsFeePolicyV3 memory) {
        return policies[token];
    }
}

contract MockLavVault is ILavVault {
    address public immutable override stakingToken;
    address public immutable override yieldToken;
    uint256 public syncCount;
    uint256 public lastSyncedBal;
    uint256 public totalYieldSynced;

    constructor(address _staking, address _yield) {
        stakingToken = _staking;
        yieldToken = _yield;
    }

    function syncYield() external override {
        syncCount++;
        uint256 currentBal = IERC20(yieldToken).balanceOf(address(this));
        uint256 delta = currentBal > lastSyncedBal ? currentBal - lastSyncedBal : 0;
        lastSyncedBal = currentBal;
        totalYieldSynced += delta;
    }
}

contract MockLavFactory is ILavFactory {
    mapping(address => bool) public vaults;

    function setVault(address vault, bool ok) external {
        vaults[vault] = ok;
    }

    function isVault(address vault) external view override returns (bool) {
        return vaults[vault];
    }
}

contract AdaptersV3EthTest is Test {
    MockWETH weth;
    MockFeeEscrowV3 escrow;
    MockFactoryV3 factory;
    MockLavFactory lavFactory;
    MockLavVault vault;
    LavAdapterPnsV3Eth adapter;

    address token = address(0x9592);
    address team = address(0x7EA171);

    function setUp() public {
        weth = new MockWETH();
        escrow = new MockFeeEscrowV3();
        factory = new MockFactoryV3(address(escrow));
        lavFactory = new MockLavFactory();
        vault = new MockLavVault(token, address(weth));

        lavFactory.setVault(address(vault), true);

        PnsLaunchV3 memory l = PnsLaunchV3({
            token: token,
            curve: address(0),
            deployer: address(this),
            creatorFeeRecipient: team,
            pairToken: address(0),
            graduationThreshold: 0,
            poolFee: 0,
            tickSpacing: 200,
            creatorTaxBps: 330,
            buybackEnabled: false,
            phase: 2,
            sweptQuote: 0,
            sweptTokens: 0,
            sweptAt: block.timestamp,
            exists: true
        });

        PnsFeePolicyV3 memory p = PnsFeePolicyV3({
            protocolFeeRecipient: address(0x263E),
            protocolFeeShareBps: 3000,
            buybackBurnBps: 5000,
            hookFeeBps: 100,
            maxInternalPriceImpactBps: 300,
            buybackVestingSeconds: 157680000
        });

        factory.setLaunch(token, l, p);

        adapter = new LavAdapterPnsV3Eth(
            address(escrow),
            address(factory),
            address(lavFactory),
            address(weth),
            2 ether,
            900
        );
    }

    function test_bindVault_v3_eth() public {
        adapter.bindVault(address(vault), token, team, 1500);
        assertTrue(adapter.bound());
        assertEq(adapter.vault(), address(vault));
        assertEq(adapter.pnsToken(), token);
        assertEq(adapter.teamWallet(), team);
        assertEq(adapter.vaultShareBps(), 1500);
        assertEq(adapter.volumeBps(), 60);
    }

    function test_bindVault_reverts_below_floor() public {
        vm.expectRevert(LavAdapterPnsV3Eth.VaultShareBelowFloor.selector);
        adapter.bindVault(address(vault), token, team, 200);
    }

    function test_bindVault_reverts_out_of_bounds() public {
        vm.expectRevert(LavAdapterPnsV3Eth.VaultShareOutOfBounds.selector);
        adapter.bindVault(address(vault), token, team, 0);

        vm.expectRevert(LavAdapterPnsV3Eth.VaultShareOutOfBounds.selector);
        adapter.bindVault(address(vault), token, team, 10001);
    }

    function test_bindVault_reverts_curve_not_supported() public {
        address curveToken = address(0x8888);
        PnsLaunchV3 memory lCurve = PnsLaunchV3({
            token: curveToken,
            curve: address(0x1234),
            deployer: address(this),
            creatorFeeRecipient: team,
            pairToken: address(0),
            graduationThreshold: 0,
            poolFee: 0,
            tickSpacing: 200,
            creatorTaxBps: 330,
            buybackEnabled: false,
            phase: 1,
            sweptQuote: 0,
            sweptTokens: 0,
            sweptAt: 0,
            exists: true
        });
        PnsFeePolicyV3 memory p = PnsFeePolicyV3({
            protocolFeeRecipient: address(0x263E),
            protocolFeeShareBps: 3000,
            buybackBurnBps: 5000,
            hookFeeBps: 100,
            maxInternalPriceImpactBps: 300,
            buybackVestingSeconds: 157680000
        });
        factory.setLaunch(curveToken, lCurve, p);

        MockLavVault vCurve = new MockLavVault(curveToken, address(weth));
        lavFactory.setVault(address(vCurve), true);

        vm.expectRevert(LavAdapterPnsV3Eth.CurveNotSupported.selector);
        adapter.bindVault(address(vCurve), curveToken, team, 1500);
    }

    function test_constructor_escrow_mismatch_reverts() public {
        MockFactoryV3 badFactory = new MockFactoryV3(address(0xDEAD));
        vm.expectRevert(LavAdapterPnsV3Eth.EscrowMismatch.selector);
        new LavAdapterPnsV3Eth(
            address(escrow),
            address(badFactory),
            address(lavFactory),
            address(weth),
            2 ether,
            900
        );
    }

    function test_pull_wraps_eth_to_weth_and_splits_v3() public {
        adapter.bindVault(address(vault), token, team, 1500);

        vm.deal(address(this), 10 ether);
        escrow.fund{value: 1 ether}(address(adapter), 1 ether);

        vm.warp(block.timestamp + 1000);
        uint256 pulled = adapter.pull();

        assertEq(pulled, 1 ether);
        assertEq(vault.syncCount(), 1);
        assertEq(vault.totalYieldSynced(), 0.15 ether);
        assertEq(weth.balanceOf(address(vault)), 0.15 ether);
        assertEq(weth.balanceOf(team), 0.85 ether);
    }

    function test_version() public view {
        assertEq(adapter.VERSION(), "lavADAPTER v1.30.0 (PNS v3, native ETH)");
    }
}
