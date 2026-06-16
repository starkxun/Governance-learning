// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

// ============================================================
//  学习模块 4：Treasury（DAO 金库）
// ============================================================
//
//  治理的目的是什么？
//  ─────────────────────────────────────────────────────────
//  光有投票机制没有意义，治理必须控制"有价值的东西"。
//  Treasury 是 DAO 实际管控的资产合约，只有通过治理（Timelock）
//  才能调用其关键函数。
//
//  这模拟了真实 DeFi 协议的架构：
//    - Compound 的 Comptroller 参数由 Governor Bravo 控制
//    - Uniswap 协议费用开关由 Uniswap DAO 控制
//    - Aave 的风险参数由 Aave DAO 控制
//
//  学习这个合约关注：
//  1. onlyTimelock 修饰符——权限的根本来源
//  2. 参数更新函数——这些才是提案真正调用的目标
//  3. 如何通过 calldatas 编码调用
//
// ============================================================

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

contract Treasury {
    // ─── 状态变量 ────────────────────────────────────────────
    address public timelock;   // 只有 Timelock 可以管理
    address public guardian;   // 紧急守护者（多签）

    // 协议参数（模拟 DeFi 协议可被治理的参数）
    uint256 public feeRate;          // 手续费率（基点，10000 = 100%）
    uint256 public maxWithdrawLimit; // 单次最大提款额
    bool    public isPaused;         // 紧急暂停

    // 受益人白名单（模拟可以接收资金的地址）
    mapping(address => bool) public whitelist;

    // ─── 事件 ────────────────────────────────────────────────
    event FeeRateUpdated(uint256 oldRate, uint256 newRate);
    event FundsTransferred(address indexed to, uint256 amount);
    event Whitelisted(address indexed account, bool status);
    event EmergencyPause(bool paused);
    event Received(address indexed from, uint256 amount);

    // ─── 修饰符 ──────────────────────────────────────────────
    // 核心：只有 Timelock 合约可以调用——治理的权威来源
    modifier onlyTimelock() {
        require(msg.sender == timelock, "Treasury: caller is not timelock");
        _;
    }

    modifier onlyGuardian() {
        require(msg.sender == guardian, "Treasury: caller is not guardian");
        _;
    }

    modifier whenNotPaused() {
        require(!isPaused, "Treasury: paused");
        _;
    }

    constructor(address _timelock, address _guardian) {
        timelock  = _timelock;
        guardian  = _guardian;
        feeRate   = 30;          // 默认 0.3%
        maxWithdrawLimit = 10 ether;
    }

    receive() external payable {
        emit Received(msg.sender, msg.value);
    }

    // ════════════════════════════════════════════════════════
    //  治理控制函数（onlyTimelock）
    //  这些函数是治理提案的真正"执行目标"
    // ════════════════════════════════════════════════════════

    // 治理提案示例 1：修改手续费率
    // 提案的 calldata = abi.encodeWithSignature("setFeeRate(uint256)", 50)
    function setFeeRate(uint256 newRate) external onlyTimelock {
        require(newRate <= 1000, "Treasury: fee too high"); // 最高 10%
        emit FeeRateUpdated(feeRate, newRate);
        feeRate = newRate;
    }

    // 治理提案示例 2：向白名单地址转账（资金使用）
    // 提案的 calldata = abi.encodeWithSignature("transfer(address,uint256)", recipient, amount)
    function transfer(address to, uint256 amount) external onlyTimelock whenNotPaused {
        require(whitelist[to], "Treasury: recipient not whitelisted");
        require(amount <= maxWithdrawLimit, "Treasury: exceeds limit");
        require(address(this).balance >= amount, "Treasury: insufficient balance");

        (bool success,) = to.call{value: amount}("");
        require(success, "Treasury: transfer failed");

        emit FundsTransferred(to, amount);
    }

    // 治理提案示例 3：更新白名单
    function setWhitelist(address account, bool status) external onlyTimelock {
        whitelist[account] = status;
        emit Whitelisted(account, status);
    }

    // 治理提案示例 4：修改提款限额
    function setMaxWithdrawLimit(uint256 newLimit) external onlyTimelock {
        maxWithdrawLimit = newLimit;
    }

    // ─── 紧急函数（Guardian）────────────────────────────────
    // Guardian 只有暂停权，没有资金动用权——防止单点失败
    function setPause(bool paused) external onlyGuardian {
        isPaused = paused;
        emit EmergencyPause(paused);
    }

    // ─── 查询 ────────────────────────────────────────────────
    function balance() external view returns (uint256) {
        return address(this).balance;
    }
}
