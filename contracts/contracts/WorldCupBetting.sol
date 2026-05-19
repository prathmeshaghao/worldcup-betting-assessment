// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/access/Ownable.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";

interface IReputationSystem {
    function updateReputation(address user, bool correct) external;
    function getReputation(address user) external view returns (uint256);
}

contract WorldCupBetting is ReentrancyGuard, Ownable {
    enum MarketStatus {
        Open,
        Closed,
        Resolved,
        Cancelled
    }

    struct Market {
        uint256 id;
        string title;
        string description;
        string[] outcomes;
        uint256 resolutionTime;
        address arbitrator;
        address tokenAddress;
        MarketStatus status;
        uint256 winningOutcome;
        address creator;
    }

    struct Bet {
        uint256 id;
        uint256 marketId;
        address bettor;
        uint256 outcome;
        uint256 amount;
        uint256 shares;
        bool claimed;
    }

    struct Listing {
        bool active;
        uint256 price;
    }

    IReputationSystem public reputationSystem;
    uint256 public marketCount;
    uint256 public betCount;

    uint256 public constant FEE_BPS = 200; // 2%
    uint256 public constant BPS_DENOMINATOR = 10000;

    mapping(uint256 => Market) public markets;
    mapping(uint256 => Bet) public bets;
    mapping(uint256 => Listing) public listings;

    mapping(uint256 => mapping(uint256 => uint256)) public outcomePools;
    mapping(uint256 => uint256[]) private marketBetIds;
    mapping(address => uint256[]) private userBetIds;
    mapping(address => uint256) private availableFees;

    constructor(address _reputationSystem) Ownable(msg.sender) {
        reputationSystem = IReputationSystem(_reputationSystem);
    }

    function createMarket(
        string memory title,
        string memory description,
        string[] memory outcomes,
        uint256 resolutionTime,
        address arbitrator,
        address tokenAddress
    ) external returns (uint256) {
        marketCount++;

        Market storage m = markets[marketCount];
        m.id = marketCount;
        m.title = title;
        m.description = description;
        m.resolutionTime = resolutionTime;
        m.arbitrator = arbitrator;
        m.tokenAddress = tokenAddress;
        m.status = MarketStatus.Open;
        m.creator = msg.sender;

        for (uint256 i = 0; i < outcomes.length; i++) {
            m.outcomes.push(outcomes[i]);
        }

        return marketCount;
    }

    function placeBet(
        uint256 marketId,
        uint256 outcome,
        uint256 amount,
        uint256 minShares
    ) external payable returns (uint256) {
        Market storage m = markets[marketId];

        require(block.timestamp < m.resolutionTime, "Market closed");
        require(m.status == MarketStatus.Open, "Market closed");

        if (m.tokenAddress == address(0)) {
            require(msg.value == amount, "Invalid ETH");
        } else {
            IERC20(m.tokenAddress).transferFrom(msg.sender, address(this), amount);
        }

        uint256 shares = calculateShares(marketId, outcome, amount);

        require(shares >= minShares, "Slippage exceeded");

        betCount++;

        bets[betCount] = Bet({
            id: betCount,
            marketId: marketId,
            bettor: msg.sender,
            outcome: outcome,
            amount: amount,
            shares: shares,
            claimed: false
        });

        outcomePools[marketId][outcome] += amount;
        marketBetIds[marketId].push(betCount);
        userBetIds[msg.sender].push(betCount);

        return betCount;
    }

    function resolveMarket(uint256 marketId, uint256 winningOutcome) external {
        Market storage m = markets[marketId];

        require(msg.sender == m.arbitrator, "Only arbitrator");
        require(block.timestamp >= m.resolutionTime, "Too early");

        m.status = MarketStatus.Resolved;
        m.winningOutcome = winningOutcome;
    }

    function claimWinnings(uint256 betId) external nonReentrant {
        Bet storage b = bets[betId];
        Market storage m = markets[b.marketId];

        require(!b.claimed, "Already claimed");

        b.claimed = true;

        bool isWinner = b.outcome == m.winningOutcome;

        reputationSystem.updateReputation(b.bettor, isWinner);

        if (!isWinner) {
            return;
        }

        uint256 totalPool = getTotalPool(b.marketId);
        uint256 winnerPool = outcomePools[b.marketId][m.winningOutcome];

        uint256 grossPayout = (b.amount * totalPool) / winnerPool;
        uint256 fee = (grossPayout * FEE_BPS) / BPS_DENOMINATOR;
        uint256 netPayout = grossPayout - fee;

        availableFees[m.tokenAddress] += fee;

        if (m.tokenAddress == address(0)) {
            payable(b.bettor).transfer(netPayout);
        } else {
            IERC20(m.tokenAddress).transfer(b.bettor, netPayout);
        }
    }

    function listPosition(uint256 betId, uint256 price) external {
        Bet storage b = bets[betId];
        require(b.bettor == msg.sender, "Not owner");

        listings[betId] = Listing({
            active: true,
            price: price
        });
    }

    function cancelListing(uint256 betId) external {
        Bet storage b = bets[betId];
        require(b.bettor == msg.sender, "Not owner");

        listings[betId].active = false;
    }

    function buyPosition(uint256 betId) external payable nonReentrant {
        Listing storage l = listings[betId];
        Bet storage b = bets[betId];
        Market storage m = markets[b.marketId];

        require(l.active, "Not listed");

        address seller = b.bettor;
        l.active = false;
        b.bettor = msg.sender;

        if (m.tokenAddress == address(0)) {
            require(msg.value == l.price, "Invalid ETH");
            payable(seller).transfer(l.price);
        } else {
            IERC20(m.tokenAddress).transferFrom(msg.sender, seller, l.price);
        }

        userBetIds[msg.sender].push(betId);
    }

    function withdrawFees(address token) external onlyOwner nonReentrant {
        uint256 amount = availableFees[token];
        require(amount > 0, "No fees");

        availableFees[token] = 0;

        if (token == address(0)) {
            payable(owner()).transfer(amount);
        } else {
            IERC20(token).transfer(owner(), amount);
        }
    }

    function getAvailableFees(address token) external view returns (uint256) {
        return availableFees[token];
    }

    function calculateShares(
        uint256,
        uint256,
        uint256 amount
    ) public pure returns (uint256) {
        return amount;
    }

    function getPrice(uint256, uint256) public pure returns (uint256) {
        return 1e18;
    }

    function getTotalPool(uint256 marketId) public view returns (uint256 total) {
        Market storage m = markets[marketId];

        for (uint256 i = 0; i < m.outcomes.length; i++) {
            total += outcomePools[marketId][i];
        }
    }

    function getUserBets(address user) external view returns (uint256[] memory) {
        return userBetIds[user];
    }

    function getMarketBets(uint256 marketId) external view returns (uint256[] memory) {
        return marketBetIds[marketId];
    }

    function getMarket(uint256 marketId)
    external
    view
    returns (
        uint256 id,
        string memory title,
        string memory description,
        string[] memory outcomes,
        uint256 resolutionTime,
        address arbitrator,
        address tokenAddress,
        MarketStatus status,
        uint256 winningOutcome,
        address creator
    )
{
    Market storage m = markets[marketId];

    return (
        m.id,
        m.title,
        m.description,
        m.outcomes,
        m.resolutionTime,
        m.arbitrator,
        m.tokenAddress,
        m.status,
        m.winningOutcome,
        m.creator
    );
}
}