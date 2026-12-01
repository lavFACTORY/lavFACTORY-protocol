// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {LavAdapterPnsEth} from "../src/adapters/LavAdapterPnsEth.sol";
import {PnsFeePolicy, PnsLaunch} from "../src/adapters/LavAdapterPns.sol";
import {
    MockWETH,
    MockPnsFeeEscrowNative,
    MockPnsFactory,
    MockLavFactory,
    MockLavVault
} from "./Mocks.sol";

contract AdaptersEthTest is Test {
    LavAdapterPnsEth public adapter;
    MockPnsFeeEscrowNative public escrow;
    MockPnsFactory public pnsFactory;
    MockLavFactory public lavFactory;
    MockWETH public weth;
    MockLavVault public vault;

    address public deployer = address(0xD1);
    address public team = address(0x7EA);
    address public treasury = address(0x78EA);
    address public pnsToken = address(0x70CE);

    function setUp() public {
        escrow = new MockPnsFeeEscrowNative();
        pnsFactory = new MockPnsFactory();
        lavFactory = new MockLavFactory();
        weth = new MockWETH();

        vm.prank(deployer);
        adapter = new LavAdapterPnsEth(
            address(escrow),
            address(pnsFactory),
            address(lavFactory),
            address(weth),
            1 ether,
            900
        );

        vault = new MockLavVault(pnsToken, address(weth), treasury);
        lavFactory.setVault(address(vault), true);

        // PNS fee policy for native ETH launch: pairToken == address(0)
        pnsFactory.setFeePolicy(pnsToken, PnsFeePolicy({
            protocolFeeRecipient: address(0xdead),
            protocolFeeShareBps: 1000,
            buybackBurnBps: 0,
            hookFeeBps: 200,
            maxInternalPriceImpactBps: 500
        }));
        pnsFactory.setLaunch(pnsToken, PnsLaunch({
            token: pnsToken,
            curve: address(0),
            deployer: deployer,
            creatorFeeRecipient: address(0),
            pairToken: address(0), // Native ETH pair
            graduationThreshold: 0,
            poolFee: 3000,
            tickSpacing: 60,
            creatorTaxBps: 100,
            buybackEnabled: false,
            phase: 2,
            sweptQuote: 0,
            sweptTokens: 0,
            sweptAt: 0,
            exists: true
        }));
    }

    function test_bindVault_eth() public {
        vm.prank(deployer);
        adapter.bindVault(address(vault), pnsToken, team, 100);

        assertTrue(adapter.bound());
        assertEq(adapter.vault(), address(vault));
        assertEq(adapter.vaultBps(), 100);
        assertEq(adapter.teamBps(), 180);
        assertEq(adapter.protocolTreasury(), treasury);
    }

    function test_pull_wraps_eth_to_weth_and_splits() public {
        vm.prank(deployer);
        adapter.bindVault(address(vault), pnsToken, team, 100);

        uint256 grossEth = 1 ether;
        vm.deal(address(escrow), grossEth);
        escrow.setBalance(address(adapter), grossEth);

        vm.warp(block.timestamp + 900 + 1);
        adapter.pull();

        uint256 expectedVault = (grossEth * 100) / 280;
        uint256 teamPart = grossEth - expectedVault;
        uint256 expectedTreasury = (teamPart * 1000) / 10000;
        uint256 expectedTeam = teamPart - expectedTreasury;

        assertEq(weth.balanceOf(address(vault)), expectedVault);
        assertEq(weth.balanceOf(treasury), expectedTreasury);
        assertEq(weth.balanceOf(team), expectedTeam);
        assertEq(weth.balanceOf(address(adapter)), 0);
        assertEq(address(adapter).balance, 0);
    }
}
