// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

// NOTE: remove console import in production
// import "hardhat/console.sol";

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { Initializable } from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import { OwnableUpgradeable } from "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import { ReentrancyGuardUpgradeable } from "@openzeppelin/contracts-upgradeable/utils/ReentrancyGuardUpgradeable.sol";
import { PausableUpgradeable } from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";

interface IMintable {
    function mint(address to, uint256 amount) external;
}

/**
 * @title Proportional Token Farm (Upgradeable)
 * @notice Staking farm where rewards per block are distributed proportionally to stake share.
 * @dev Reward accounting is "lazy": updated for a user on deposit/withdraw/claim.
 */
contract TokenFarm is Initializable, OwnableUpgradeable, ReentrancyGuardUpgradeable, PausableUpgradeable {
    // -------------------------
    // Storage
    // -------------------------

    string public constant NAME = "Proportional Token Farm";

    IMintable public rewardToken;   // reward token (must allow TokenFarm to mint OR pre-fund and switch to transfers)
    IERC20    public stakeToken;    // LP token to stake (ERC20)

    uint256 public rewardPerBlock;  // total rewards emitted per block across all stakers (in rewardToken decimals)
    uint256 public totalStaked;     // total staked LP tokens

    // fee charged when claiming rewards, in basis points (100 = 1%)
    uint256 public claimFeeBps;     
    uint256 public accumulatedFees; // collected claim fees (in reward token units)

    struct User {
        uint256 staked;
        uint256 checkpoint;      // last block accounted for this user
        uint256 pendingRewards;  // rewards accrued but not yet claimed
        bool    isStaking;
    }

    mapping(address => User) public users;

    // -------------------------
    // Events
    // -------------------------

    event Deposit(address indexed user, uint256 amount);
    event Withdraw(address indexed user, uint256 amount);
    event RewardsClaimed(address indexed user, uint256 grossAmount, uint256 fee, uint256 netAmount);
    event RewardPerBlockUpdated(uint256 oldValue, uint256 newValue);
    event ClaimFeeUpdated(uint256 oldValue, uint256 newValue);
    event FeesWithdrawn(uint256 amount);
    event Checkpointed(address indexed user, uint256 upToBlock);

    // -------------------------
    // Modifiers
    // -------------------------

    modifier onlyStaker() {
        require(users[msg.sender].staked > 0, "Not staking");
        _;
    }

    // -------------------------
    // Init
    // -------------------------

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /**
     * @param _rewardToken  Address of reward token (IMintable or pre-funded with transfer logic if you adapt)
     * @param _stakeToken   Address of LP token (IERC20)
     * @param _owner        Initial owner
     * @param _rewardPerBlk Reward per block (e.g., 1e18 for 1 token)
     * @param _claimFeeBps  Fee in bps applied on reward claims (max 1000 = 10% as a safety bound)
     */
    function initialize(
        IMintable _rewardToken,
        IERC20 _stakeToken,
        address _owner,
        uint256 _rewardPerBlk,
        uint256 _claimFeeBps
    ) external initializer {
        require(address(_rewardToken) != address(0), "rewardToken=0");
        require(address(_stakeToken) != address(0), "stakeToken=0");
        require(_owner != address(0), "owner=0");
        require(_claimFeeBps <= 1_000, "fee too high");

        __Ownable_init(_owner);
        __ReentrancyGuard_init();
        __Pausable_init();

        rewardToken   = _rewardToken;
        stakeToken    = _stakeToken;
        rewardPerBlock = _rewardPerBlk > 0 ? _rewardPerBlk : 1e18;
        claimFeeBps    = _claimFeeBps;
    }

    // -------------------------
    // Admin
    // -------------------------

    function setRewardPerBlock(uint256 newRewardPerBlock) external onlyOwner {
        emit RewardPerBlockUpdated(rewardPerBlock, newRewardPerBlock);
        rewardPerBlock = newRewardPerBlock;
    }

    function setClaimFeeBps(uint256 newFeeBps) external onlyOwner {
        require(newFeeBps <= 1_000, "fee too high");
        emit ClaimFeeUpdated(claimFeeBps, newFeeBps);
        claimFeeBps = newFeeBps;
    }

    function withdrawFees(address to) external onlyOwner {
        require(to != address(0), "to=0");
        uint256 amount = accumulatedFees;
        require(amount > 0, "no fees");
        accumulatedFees = 0;
        rewardToken.mint(to, amount); // If you prefer pre-fund/transfer model, change this to transfer
        emit FeesWithdrawn(amount);
    }

    function pause() external onlyOwner { _pause(); }
    function unpause() external onlyOwner { _unpause(); }

    // -------------------------
    // User actions
    // -------------------------

    function deposit(uint256 amount) external nonReentrant whenNotPaused {
        require(amount > 0, "amount=0");

        _checkpoint(msg.sender);

        // pull tokens
        require(stakeToken.transferFrom(msg.sender, address(this), amount), "transferFrom failed");

        users[msg.sender].staked += amount;
        totalStaked += amount;
        users[msg.sender].isStaking = true;

        emit Deposit(msg.sender, amount);
    }

    function withdraw(uint256 amount) external nonReentrant onlyStaker {
        require(amount > 0, "amount=0");
        User storage u = users[msg.sender];
        require(u.staked >= amount, "insufficient staked");

        _checkpoint(msg.sender);

        u.staked -= amount;
        totalStaked -= amount;
        if (u.staked == 0) {
            u.isStaking = false;
        }

        require(stakeToken.transfer(msg.sender, amount), "transfer failed");
        emit Withdraw(msg.sender, amount);
    }

    function withdrawAll() external nonReentrant onlyStaker {
        uint256 amount = users[msg.sender].staked;
        _checkpoint(msg.sender);

        users[msg.sender].staked = 0;
        totalStaked -= amount;
        users[msg.sender].isStaking = false;

        require(stakeToken.transfer(msg.sender, amount), "transfer failed");
        emit Withdraw(msg.sender, amount);
    }

    function claimRewards() external nonReentrant {
        _checkpoint(msg.sender);

        uint256 pending = users[msg.sender].pendingRewards;
        require(pending > 0, "no rewards");

        users[msg.sender].pendingRewards = 0;

        uint256 fee = (pending * claimFeeBps) / 10_000;
        uint256 net  = pending - fee;

        if (fee > 0) {
            accumulatedFees += fee;
        }

        // Mint rewards (or transfer if you adapt to pre-fund model)
        rewardToken.mint(msg.sender, net);

        emit RewardsClaimed(msg.sender, pending, fee, net);
    }

    // -------------------------
    // Internal accounting
    // -------------------------

    function _checkpoint(address account) internal {
        User storage u = users[account];

        uint256 last = u.checkpoint;
        uint256 curr = block.number;

        // initialize checkpoint if first time
        if (last == 0) {
            u.checkpoint = curr;
            emit Checkpointed(account, curr);
            return;
        }

        if (curr <= last) {
            return;
        }

        if (u.staked > 0 && totalStaked > 0 && rewardPerBlock > 0) {
            uint256 blocks = curr - last;
            // share = u.staked / totalStaked; reward = rewardPerBlock * blocks * share
            uint256 share = (u.staked * 1e18) / totalStaked;
            uint256 reward = (rewardPerBlock * blocks * share) / 1e18;
            u.pendingRewards += reward;
        }

        u.checkpoint = curr;
        emit Checkpointed(account, curr);
    }
}
