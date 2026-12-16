// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.24;

/// @title LavAdapterPnsV3Eth: lavADAPTER v1.30.0 (PNS v3, native ETH)
/// @author lavFACTORY protocol author
/// @notice Versioning specification:
///         * "1." : lavADAPTER Gen 1 family.
///         * Tens digit ("3x") : launchpad protocol (3 = PNS v3).
///         * Units digit ("x0") : quote / yield asset:
///           - 0 = native ETH / WETH (matches on-chain convention where pairToken == address(0))
///           - 1 = USDG
///           - 2 = RWA / Tokenized Equities
///           - 9 = Generic / Custom ERC-20 (3..8 reserved)
///         * Patch (".0") : implementation revision.
///         * Legacy note: releases below v1.30.0 (e.g. v1.0.1, v1.0.0-BETA) are pre-scheme
///           and are not decoded by this positional convention.
///
///         Variant of LavAdapterPns for PNS v3 launches paired with native ETH.
///         PNS v3 launches straight into a concentrated liquidity pool with zero bonding curve.
///         Creator fees accrue in the PNS v3 fee escrow in native ETH.
///         This adapter claims the ETH, wraps it into WETH and splits the WETH cleanly:
///         the vault share goes to a LAV whose yield token is WETH, and the remainder (100% of the team part)
///         goes directly to the team wallet with zero protocol fee deductions.
///         A strict floor of MIN_VAULT_VOLUME_BPS (0.10% of trading volume) is enforced at binding time
///         against the token's total creator fee revenue.
///         No admin, no proxy. The team wallet can only be changed by itself, in two steps.
///
/// All rights reserved.

interface IERC20 {
    function balanceOf(address) external view returns (uint256);
    function transfer(address, uint256) external returns (bool);
    function decimals() external view returns (uint8);
}

interface IPnsFeeEscrowNativeV3 {
    function claim(uint256 amount) external returns (uint256);
    function balanceOf(address recipient) external view returns (uint256);
}

struct PnsFeePolicyV3 {
    address protocolFeeRecipient;
    uint16 protocolFeeShareBps;
    uint16 buybackBurnBps;
    uint16 hookFeeBps;
    uint16 maxInternalPriceImpactBps;
    uint64 buybackVestingSeconds;
}

struct PnsLaunchV3 {
    address token;
    address curve;
    address deployer;
    address creatorFeeRecipient;
    address pairToken;
    uint256 graduationThreshold;
    uint24 poolFee;
    int24 tickSpacing;
    uint16 creatorTaxBps;
    bool buybackEnabled;
    uint8 phase;
    uint256 sweptQuote;
    uint256 sweptTokens;
    uint256 sweptAt;
    bool exists;
}

interface IPnsFactoryV3 {
    function getLaunchedToken(address token) external view returns (PnsLaunchV3 memory);
    function getLaunchFeePolicy(address token) external view returns (PnsFeePolicyV3 memory);
    function feeEscrow() external view returns (address);
}

interface ILavVault {
    function stakingToken() external view returns (address);
    function yieldToken() external view returns (address);
    function syncYield() external;
}

interface ILavFactory {
    function isVault(address) external view returns (bool);
}

interface IWETH {
    function deposit() external payable;
}

contract LavAdapterPnsV3Eth {
    string public constant VERSION = "lavADAPTER v1.30.0 (PNS v3, native ETH)";

    /// @notice Hard floor for the LAV share, in bps of trading volume (0.10%).
    uint16 public constant MIN_VAULT_VOLUME_BPS = 10;
    uint256 internal constant BPS = 10_000;

    uint256 public constant MIN_PULL_INTERVAL_FLOOR = 900;
    uint256 public constant MAX_PULL_CAP_WEI = 2 ether;
    uint256 internal constant SYNC_GAS = 300_000;

    IPnsFeeEscrowNativeV3 public immutable escrow;
    IPnsFactoryV3 public immutable pnsFactory;
    ILavFactory public immutable lavFactory;
    address public immutable weth;
    address public immutable deployer;
    uint256 public immutable maxPullPerCall;
    uint256 public immutable minPullInterval;

    address public pnsToken;
    address public vault;
    address public teamWallet;
    address public pendingTeamWallet;

    /// @notice Share of incoming creator fees routed to the vault (bps of fees).
    uint16 public vaultShareBps;

    /// @notice Effective share of trading volume routed to the vault (bps of volume).
    uint16 public volumeBps;

    bool public bound;

    uint256 public vaultOwed;
    uint256 public teamOwed;
    uint256 public lastPull;

    bool private locked;

    event Bound(address indexed vault, address indexed token, uint16 vaultShareBps, uint16 volumeBps);
    event Pulled(uint256 total, uint256 toVault, uint256 toTeam);
    event VaultOwedAccrued(uint256 amount);
    event TeamOwedAccrued(uint256 amount);
    event VaultOwedPaid(uint256 amount);
    event TeamOwedPaid(uint256 amount);
    event TeamWalletProposed(address indexed proposed);
    event TeamWalletChanged(address indexed newWallet);

    error NotDeployer();
    error AlreadyBound();
    error NotVault();
    error WrongVaultTokens();
    error NotLaunched();
    error CurveNotSupported();
    error BuybackNotSupported();
    error NotTeam();
    error NotPending();
    error ZeroAddress();
    error EscrowMismatch();
    error InvalidTotalBps();
    error VaultShareOutOfBounds();
    error VaultShareBelowFloor();
    error IntervalTooShort();
    error CapTooHigh();
    error TransferFailed();
    error Reentrancy();
    error WethNot18Decimals();

    constructor(
        address _escrow,
        address _pnsFactory,
        address _lavFactory,
        address _weth,
        uint256 _maxPullPerCall,
        uint256 _minPullInterval
    ) {
        if (_escrow == address(0) || _pnsFactory == address(0) || _lavFactory == address(0) || _weth == address(0)) {
            revert ZeroAddress();
        }
        if (IPnsFactoryV3(_pnsFactory).feeEscrow() != _escrow) revert EscrowMismatch();
        require(_weth.code.length > 0, "WETH not a contract");
        if (IERC20(_weth).decimals() != 18) revert WethNot18Decimals();
        require(_maxPullPerCall > 0, "Zero cap");
        if (_minPullInterval < MIN_PULL_INTERVAL_FLOOR) revert IntervalTooShort();
        if (_maxPullPerCall > MAX_PULL_CAP_WEI) revert CapTooHigh();

        escrow = IPnsFeeEscrowNativeV3(_escrow);
        pnsFactory = IPnsFactoryV3(_pnsFactory);
        lavFactory = ILavFactory(_lavFactory);
        weth = _weth;
        maxPullPerCall = _maxPullPerCall;
        minPullInterval = _minPullInterval;
        deployer = msg.sender;
    }

    function bindVault(address _vault, address token, address _teamWallet, uint16 _vaultShareBps) external {
        if (msg.sender != deployer) revert NotDeployer();
        if (bound) revert AlreadyBound();
        if (_teamWallet == address(0)) revert ZeroAddress();
        if (!lavFactory.isVault(_vault)) revert NotVault();

        ILavVault v = ILavVault(_vault);
        if (v.stakingToken() != token || v.yieldToken() != weth) revert WrongVaultTokens();

        PnsLaunchV3 memory l = pnsFactory.getLaunchedToken(token);
        if (!l.exists || l.pairToken != address(0)) revert NotLaunched();
        if (l.curve != address(0)) revert CurveNotSupported();
        if (l.buybackEnabled) revert BuybackNotSupported();

        if (_vaultShareBps == 0 || _vaultShareBps > BPS) revert VaultShareOutOfBounds();

        PnsFeePolicyV3 memory p = pnsFactory.getLaunchFeePolicy(token);

        uint256 base = (uint256(p.hookFeeBps) * (BPS - p.protocolFeeShareBps)) / BPS;
        uint256 totalCreatorBps = base + l.creatorTaxBps;
        if (totalCreatorBps > BPS) revert InvalidTotalBps();

        uint256 computedVolumeBps = (uint256(_vaultShareBps) * totalCreatorBps) / BPS;
        if (computedVolumeBps < MIN_VAULT_VOLUME_BPS) revert VaultShareBelowFloor();

        bound = true;
        vault = _vault;
        pnsToken = token;
        teamWallet = _teamWallet;
        vaultShareBps = _vaultShareBps;
        volumeBps = uint16(computedVolumeBps);

        emit Bound(_vault, token, _vaultShareBps, uint16(computedVolumeBps));
    }

    receive() external payable {}

    modifier nonReentrant() {
        if (locked) revert Reentrancy();
        locked = true;
        _;
        locked = false;
    }

    function pull() external nonReentrant returns (uint256 total) {
        if (!bound) return 0;
        if (block.timestamp < lastPull + minPullInterval) return 0;

        uint256 bal = IERC20(weth).balanceOf(address(this)) + address(this).balance;
        uint256 owed = teamOwed + vaultOwed;
        uint256 local = bal > owed ? bal - owed : 0;
        uint256 want = local + escrow.balanceOf(address(this));

        uint256 target = want > maxPullPerCall ? maxPullPerCall : want;
        if (target == 0) return 0;
        lastPull = block.timestamp;

        uint256 fromLocal = local > target ? target : local;
        uint256 received;
        if (target > fromLocal) {
            uint256 before = address(this).balance;
            escrow.claim(target - fromLocal);
            received = address(this).balance - before;
        }
        total = fromLocal + received;
        if (total > target) total = target;
        if (total == 0) return 0;

        uint256 native = address(this).balance;
        if (native > 0) IWETH(weth).deposit{value: native}();

        uint256 toVault = (total * vaultShareBps) / BPS;
        uint256 toTeam = total - toVault;

        if (toVault > 0) {
            if (_tryTransfer(vault, toVault)) {
                try ILavVault(vault).syncYield{gas: SYNC_GAS}() {} catch {}
            } else {
                vaultOwed += toVault;
                emit VaultOwedAccrued(toVault);
            }
        }
        if (toTeam > 0 && !_tryTransfer(teamWallet, toTeam)) {
            teamOwed += toTeam;
            emit TeamOwedAccrued(toTeam);
        }
        emit Pulled(total, toVault, toTeam);
    }

    function _tryTransfer(address to, uint256 amount) internal returns (bool) {
        (bool ok, bytes memory d) = weth.call(abi.encodeWithSelector(IERC20.transfer.selector, to, amount));
        return ok && (d.length == 0 || abi.decode(d, (bool)));
    }

    function claimVaultOwed() external nonReentrant {
        uint256 a = vaultOwed;
        if (a == 0) return;
        vaultOwed = 0;
        if (!_tryTransfer(vault, a)) revert TransferFailed();
        try ILavVault(vault).syncYield{gas: SYNC_GAS}() {} catch {}
        emit VaultOwedPaid(a);
    }

    function claimTeamOwed() external nonReentrant {
        uint256 a = teamOwed;
        if (a == 0) return;
        teamOwed = 0;
        if (!_tryTransfer(teamWallet, a)) revert TransferFailed();
        emit TeamOwedPaid(a);
    }

    function transferTeamWallet(address next) external {
        if (msg.sender != teamWallet) revert NotTeam();
        if (next == address(0)) revert ZeroAddress();
        pendingTeamWallet = next;
        emit TeamWalletProposed(next);
    }

    function acceptTeamWallet() external {
        if (msg.sender != pendingTeamWallet) revert NotPending();
        teamWallet = msg.sender;
        pendingTeamWallet = address(0);
        emit TeamWalletChanged(msg.sender);
    }
}
