// SPDX-License-Identifier: MIT
pragma solidity ^0.8.18;

// Useful for debugging. Remove when deploying to a live network.
import "hardhat/console.sol";

import "./DappToken.sol";
import "./LPToken.sol";
import "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import "@openzeppelin/contracts/access/Ownable.sol";

/**
 * @title Proportional Token Farm
 * @notice A staking farm where rewards are distributed proportionally to the total staked amount.
 * @dev Implements upgradeable pattern for future V2 with multiple LP tokens
 */
contract TokenFarm is Initializable, Ownable {
    //
    // State Variables
    //
    string public name = "Proportional Token Farm";
    DappToken public dappToken;
    LPToken public lpToken;

    uint256 public rewardPerBlock; // Reward per block (total for all users)
    uint256 public totalStakingBalance; // Total tokens in staking
    uint256 public withdrawalFeePercentage; // Fee percentage when claiming rewards (in basis points, e.g., 100 = 1%)
    uint256 public accumulatedFees; // Accumulated fees from reward claims

    address[] public stakers;

    // Struct for user staking information
    struct UserStakeInfo {
        uint256 stakingBalance;
        uint256 checkpoint;
        uint256 pendingRewards;
        bool hasStaked;
        bool isStaking;
    }

    // Mapping from user address to their staking information
    mapping(address => UserStakeInfo) public users;

    // Events
    event Deposit(address indexed user, uint256 amount);
    event Withdraw(address indexed user, uint256 amount);
    event RewardsClaimed(address indexed user, uint256 amount);
    event RewardsDistributed(address indexed user, uint256 amount);
    event RewardPerBlockUpdated(uint256 oldValue, uint256 newValue);
    event WithdrawalFeeUpdated(uint256 oldValue, uint256 newValue);
    event FeesWithdrawn(uint256 amount);

    // Constructor
    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }
    
    /**
     * @notice Initializes the contract with token addresses and initial reward rate
     * @param _dappToken Address of the reward token
     * @param _lpToken Address of the LP token used for staking
     * @param initialOwner Address of the contract owner
     */
    function initialize(
        DappToken _dappToken, 
        LPToken _lpToken,
        address initialOwner
    ) public initializer {
        // Set the instances of DappToken and LPToken contracts
        dappToken = _dappToken;
        lpToken = _lpToken;
        rewardPerBlock = 1e18; // Default 1 token per block
        withdrawalFeePercentage = 100; // Default 1% fee (100 basis points)
        
        // Initialize Ownable
        _transferOwnership(initialOwner);
    }

    /**
     * @notice Deposits LP tokens for staking.
     * @param _amount Amount of LP tokens to deposit.
     */
    function deposit(uint256 _amount) external {
        // Verify that _amount is greater than 0
        require(_amount > 0, "Amount must be greater than 0");
        
        // Call distributeRewards before updating balances to ensure pending rewards are calculated
        distributeRewards(msg.sender);
        
        // Transfer LP tokens from the user to this contract
        lpToken.transferFrom(msg.sender, address(this), _amount);

        // Update the user's staking balance
        users[msg.sender].stakingBalance += _amount;
        totalStakingBalance += _amount;
        
        // If the user has never staked before, add them to the stakers array and set hasStaked to true
        if (!users[msg.sender].hasStaked) {
            stakers.push(msg.sender);
            users[msg.sender].hasStaked = true;
        }
        
        // Update the user's isStaking to true
        users[msg.sender].isStaking = true;

        // If the user's checkpoint is empty, initialize it with the current block number
        if (users[msg.sender].checkpoint == 0) {
            users[msg.sender].checkpoint = block.number;
        }

        // Emit a deposit event
        emit Deposit(msg.sender, _amount);
    }

    /**
     * @notice Withdraws all LP tokens from staking.
     */
    function withdraw() external onlyStaker {
        // Verify that the staking balance is greater than 0
        uint256 balance = users[msg.sender].stakingBalance;
        require(balance > 0, "No tokens staked");
        
        // Call distributeRewards to calculate and update pending rewards before resetting the balance
        distributeRewards(msg.sender);

        // Reset the user's stakingBalance to 0
        users[msg.sender].stakingBalance = 0;
        
        // Reduce totalStakingBalance by the withdrawn balance
        totalStakingBalance -= balance;
        
        // Update the user's isStaking to false
        users[msg.sender].isStaking = false;

        // Transfer LP tokens back to the user
        lpToken.transfer(msg.sender, balance);

        // Emit a withdraw event
        emit Withdraw(msg.sender, balance);
    }

    /**
     * @notice Claims pending rewards.
     */
    function claimRewards() external {
        // Ensure rewards are up to date
        distributeRewards(msg.sender);
        
        // Get the user's pending rewards amount
        uint256 pendingAmount = users[msg.sender].pendingRewards;

        // Verify that the pending rewards amount is greater than 0
        require(pendingAmount > 0, "No rewards to claim");
        
        // Calculate fee if applicable
        uint256 fee = (pendingAmount * withdrawalFeePercentage) / 10000;
        uint256 amountAfterFee = pendingAmount - fee;
        
        // Add fee to accumulated fees
        accumulatedFees += fee;
        
        // Reset the user's pending rewards to 0
        users[msg.sender].pendingRewards = 0;

        // Call the mint function in the DappToken contract to transfer the rewards to the user
        dappToken.mint(msg.sender, amountAfterFee);

        // Emit a rewards claimed event
        emit RewardsClaimed(msg.sender, amountAfterFee);
    }

    /**
     * @notice Distributes rewards to all users staking.
     */
    function distributeRewardsAll() external onlyOwner {
        // Iterate over all users in staking stored in the stakers array
        for (uint256 i = 0; i < stakers.length; i++) {
            address staker = stakers[i];
            // For each user, if they are staking, call distributeRewards
            if (users[staker].isStaking) {
                distributeRewards(staker);
            }
        }
        
        // Emit an event indicating rewards have been distributed
        emit RewardsDistributed(msg.sender, block.number);
    }

    /**
     * @notice Calculates and distributes rewards proportionally to the total staking.
     * @dev The function considers the percentage of tokens each user has staked relative to
     * the total staked tokens (`totalStakingBalance`).
     *
     * How it works:
     * 1. Calculate the number of blocks passed since the user's last checkpoint.
     * 2. Calculate the user's proportional share:
     *    share = stakingBalance[beneficiary] / totalStakingBalance
     * 3. Determine the user's rewards by multiplying their proportional share
     *    by the rewards per block (`rewardPerBlock`) and the blocks passed:
     *    reward = rewardPerBlock * blocksPassed * share
     * 4. Accumulate the calculated rewards in `users[beneficiary].pendingRewards`.
     * 5. Update the user's checkpoint to the current block.
     *
     * Example:
     * - Assume:
     *   User A staked 100 tokens.
     *   User B staked 300 tokens.
     *   Total staking (`totalStakingBalance`) = 400 tokens.
     *   `rewardPerBlock` = 1e18 (1 token total per block).
     *   10 blocks have passed since the last checkpoint.
     *
     * Calculation:
     * - User A's share:
     *   shareA = 100 / 400 = 0.25 (25%)
     *   rewardA = 1e18 * 10 * 0.25 = 2.5e18 (2.5 tokens).
     *
     * - User B's share:
     *   shareB = 300 / 400 = 0.75 (75%)
     *   rewardB = 1e18 * 10 * 0.75 = 7.5e18 (7.5 tokens).
     *
     * Result:
     * - User A accumulates 2.5e18 in `pendingRewards`.
     * - User B accumulates 7.5e18 in `pendingRewards`.
     *
     * Note:
     * This system ensures that rewards are distributed proportionally and fairly
     * among all users based on their contribution to the total staking.
     */
    function distributeRewards(address beneficiary) private {
        // Get the user's last checkpoint
        uint256 checkpoint = users[beneficiary].checkpoint;
        
        // Only proceed if current block > checkpoint and there are staked tokens
        if (block.number <= checkpoint || totalStakingBalance == 0) {
            return;
        }
        
        // Calculate blocks passed since last checkpoint
        uint256 blocksPassed = block.number - checkpoint;
        
        // Calculate user's share of the rewards
        uint256 userBalance = users[beneficiary].stakingBalance;
        
        // Only calculate rewards if user has staked tokens
        if (userBalance > 0) {
            // Calculate proportion: userBalance / totalStakingBalance
            uint256 share = (userBalance * 1e18) / totalStakingBalance; // Using 1e18 for precision
            
            // Calculate reward: rewardPerBlock * blocksPassed * share / 1e18
            uint256 reward = (rewardPerBlock * blocksPassed * share) / 1e18;
            
            // Update pending rewards
            users[beneficiary].pendingRewards += reward;
        }
        
        // Update checkpoint to current block
        users[beneficiary].checkpoint = block.number;
    }
}
