import { expect } from "chai";
import { ethers, upgrades } from "hardhat";
import { TokenFarm, DAppToken, LPToken } from "../typechain-types";
import { SignerWithAddress } from "@nomicfoundation/hardhat-ethers/signers";
import { mine } from "@nomicfoundation/hardhat-network-helpers";

describe("TokenFarm", function () {
  // We define variables to reuse the same setup in every test
  let tokenFarm: TokenFarm;
  let dappToken: DAppToken;
  let lpToken: LPToken;
  let owner: SignerWithAddress;
  let user1: SignerWithAddress;
  let user2: SignerWithAddress;

  // Constants for testing
  const INITIAL_LP_SUPPLY = ethers.parseEther("10000");
  const STAKE_AMOUNT = ethers.parseEther("100");
  const BLOCKS_TO_MINE = 10;

  // Setup before tests
  before(async () => {
    [owner, user1, user2] = await ethers.getSigners();

    // Deploy DappToken
    const dappTokenFactory = await ethers.getContractFactory("DAppToken");
    dappToken = await dappTokenFactory.deploy(owner.address) as DAppToken;
    await dappToken.waitForDeployment();

    // Deploy LPToken
    const lpTokenFactory = await ethers.getContractFactory("LPToken");
    lpToken = await lpTokenFactory.deploy(owner.address) as LPToken;
    await lpToken.waitForDeployment();

    // Deploy TokenFarm as upgradeable
    const tokenFarmFactory = await ethers.getContractFactory("TokenFarm");
    tokenFarm = await upgrades.deployProxy(
      tokenFarmFactory,
      [await dappToken.getAddress(), await lpToken.getAddress(), owner.address],
      { initializer: 'initialize' }
    ) as TokenFarm;
    await tokenFarm.waitForDeployment();

    // Mint LP tokens to users for testing
    await lpToken.mint(user1.address, INITIAL_LP_SUPPLY);
    await lpToken.mint(user2.address, INITIAL_LP_SUPPLY);

    // Approve TokenFarm to spend LP tokens
    await lpToken.connect(user1).approve(await tokenFarm.getAddress(), INITIAL_LP_SUPPLY);
    await lpToken.connect(user2).approve(await tokenFarm.getAddress(), INITIAL_LP_SUPPLY);
  });

  describe("Deployment", function () {
    it("Should set the correct token addresses", async function () {
      expect(await tokenFarm.dappToken()).to.equal(await dappToken.getAddress());
      expect(await tokenFarm.lpToken()).to.equal(await lpToken.getAddress());
    });

    it("Should set the correct owner", async function () {
      expect(await tokenFarm.owner()).to.equal(owner.address);
    });

    it("Should have default reward per block set", async function () {
      expect(await tokenFarm.rewardPerBlock()).to.equal(ethers.parseEther("1"));
    });
  });

  describe("Staking Functionality", function () {
    it("Should allow users to deposit LP tokens", async function () {
      // User1 deposits LP tokens
      await tokenFarm.connect(user1).deposit(STAKE_AMOUNT);
      
      // Check user's staking info
      const userInfo = await tokenFarm.users(user1.address);
      expect(userInfo.stakingBalance).to.equal(STAKE_AMOUNT);
      expect(userInfo.hasStaked).to.be.true;
      expect(userInfo.isStaking).to.be.true;
      
      // Check contract state
      expect(await tokenFarm.totalStakingBalance()).to.equal(STAKE_AMOUNT);
      
      // Check LP token balances
      expect(await lpToken.balanceOf(await tokenFarm.getAddress())).to.equal(STAKE_AMOUNT);
    });

    it("Should reject deposits of 0 tokens", async function () {
      await expect(tokenFarm.connect(user1).deposit(0))
        .to.be.revertedWith("Amount must be greater than 0");
    });

    it("Should allow multiple users to stake", async function () {
      // User2 deposits LP tokens
      await tokenFarm.connect(user2).deposit(STAKE_AMOUNT);
      
      // Check user's staking info
      const userInfo = await tokenFarm.users(user2.address);
      expect(userInfo.stakingBalance).to.equal(STAKE_AMOUNT);
      
      // Check contract state
      expect(await tokenFarm.totalStakingBalance()).to.equal(STAKE_AMOUNT.mul(2));
    });
  });

  describe("Reward Distribution", function () {
    it("Should distribute rewards proportionally", async function () {
      // Mine blocks to accumulate rewards
      await mine(BLOCKS_TO_MINE);
      
      // Distribute rewards to all stakers
      await tokenFarm.connect(owner).distributeRewardsAll();
      
      // Get user info after rewards distribution
      const user1Info = await tokenFarm.users(user1.address);
      const user2Info = await tokenFarm.users(user2.address);
      
      // Both users should have equal rewards since they staked the same amount
      expect(user1Info.pendingRewards).to.equal(user2Info.pendingRewards);
      expect(user1Info.pendingRewards).to.be.gt(0);
    });

    it("Should allow users to claim rewards", async function () {
      // Get initial pending rewards
      const initialPendingRewards = (await tokenFarm.users(user1.address)).pendingRewards;
      expect(initialPendingRewards).to.be.gt(0);
      
      // Calculate expected fee
      const feePercentage = await tokenFarm.withdrawalFeePercentage();
      const expectedFee = initialPendingRewards.mul(feePercentage).div(10000);
      const expectedReward = initialPendingRewards.sub(expectedFee);
      
      // Initial token balance
      const initialTokenBalance = await dappToken.balanceOf(user1.address);
      
      // Claim rewards
      await tokenFarm.connect(user1).claimRewards();
      
      // Check user's rewards were reset
      const userInfo = await tokenFarm.users(user1.address);
      expect(userInfo.pendingRewards).to.equal(0);
      
      // Check user received correct amount of tokens
      const finalTokenBalance = await dappToken.balanceOf(user1.address);
      expect(finalTokenBalance.sub(initialTokenBalance)).to.equal(expectedReward);
      
      // Check accumulated fees
      expect(await tokenFarm.accumulatedFees()).to.equal(expectedFee);
    });
  });

  describe("Withdrawal Functionality", function () {
    it("Should allow users to withdraw staked tokens", async function () {
      // Initial balances
      const initialLPBalance = await lpToken.balanceOf(user2.address);
      const initialStakingBalance = (await tokenFarm.users(user2.address)).stakingBalance;
      
      // Withdraw staked tokens
      await tokenFarm.connect(user2).withdraw();
      
      // Check user's staking info
      const userInfo = await tokenFarm.users(user2.address);
      expect(userInfo.stakingBalance).to.equal(0);
      expect(userInfo.isStaking).to.be.false;
      
      // Check LP token was returned
      const finalLPBalance = await lpToken.balanceOf(user2.address);
      expect(finalLPBalance.sub(initialLPBalance)).to.equal(initialStakingBalance);
      
      // Check contract state
      expect(await tokenFarm.totalStakingBalance()).to.equal(STAKE_AMOUNT);
    });

    it("Should prevent non-stakers from withdrawing", async function () {
      await expect(tokenFarm.connect(user2).withdraw())
        .to.be.revertedWith("Not staking");
    });
  });

  describe("Owner Functions", function () {
    it("Should allow owner to update reward per block", async function () {
      const newRewardPerBlock = ethers.parseEther("2");
      await tokenFarm.connect(owner).setRewardPerBlock(newRewardPerBlock);
      expect(await tokenFarm.rewardPerBlock()).to.equal(newRewardPerBlock);
    });

    it("Should allow owner to update withdrawal fee", async function () {
      const newFeePercentage = 200; // 2%
      await tokenFarm.connect(owner).setWithdrawalFee(newFeePercentage);
      expect(await tokenFarm.withdrawalFeePercentage()).to.equal(newFeePercentage);
    });

    it("Should allow owner to withdraw accumulated fees", async function () {
      // Ensure there are fees to withdraw
      const initialFees = await tokenFarm.accumulatedFees();
      expect(initialFees).to.be.gt(0);
      
      // Initial token balance
      const initialTokenBalance = await dappToken.balanceOf(owner.address);
      
      // Withdraw fees
      await tokenFarm.connect(owner).withdrawFees();
      
      // Check fees were reset
      expect(await tokenFarm.accumulatedFees()).to.equal(0);
      
      // Check owner received fees
      const finalTokenBalance = await dappToken.balanceOf(owner.address);
      expect(finalTokenBalance.sub(initialTokenBalance)).to.equal(initialFees);
    });

    it("Should prevent non-owners from calling owner functions", async function () {
      await expect(tokenFarm.connect(user1).setRewardPerBlock(ethers.parseEther("3")))
        .to.be.reverted;
      
      await expect(tokenFarm.connect(user1).setWithdrawalFee(300))
        .to.be.reverted;
      
      await expect(tokenFarm.connect(user1).withdrawFees())
        .to.be.reverted;
      
      await expect(tokenFarm.connect(user1).distributeRewardsAll())
        .to.be.reverted;
    });
  });
});
