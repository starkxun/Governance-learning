// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

// ============================================================
//  部署脚本 & 使用说明
// ============================================================
//
//  部署顺序（有依赖关系，顺序不能乱）：
//  1. GovToken   → 独立，无依赖
//  2. Timelock   → 需要知道 Governor 地址（用占位符）
//  3. Governor   → 需要 GovToken + Timelock
//  4. Treasury   → 需要 Timelock
//  5. 更新角色   → 把 Timelock 的 PROPOSER/EXECUTOR 权限给 Governor
//
//  典型的循环依赖问题：
//  Timelock 需要 Governor 地址，Governor 需要 Timelock 地址
//  解决方案：先部署 Timelock（用 deployer 作为占位），
//            再部署 Governor，最后更新 Timelock 角色
//
// ============================================================

import {Script, console} from "forge-std/Script.sol";
import {GovToken}  from "../src/GovToken.sol";
import {Timelock}  from "../src/Timelock.sol";
import {Governor}  from "../src/Governor.sol";
import {Treasury}  from "../src/Treasury.sol";

contract DeployGovernance is Script {
    // ─── 参数配置（可根据网络调整）──────────────────────────
    uint256 constant TIMELOCK_DELAY      = 2 days;
    uint256 constant VOTING_DELAY        = 7200;    // ~1 天（12秒/块）
    uint256 constant VOTING_PERIOD       = 50400;   // ~7 天
    uint256 constant PROPOSAL_THRESHOLD  = 1_000e18;
    uint256 constant QUORUM_NUMERATOR    = 4;       // 4%

    function run() external returns (
        GovToken  govToken,
        Timelock  timelockContract,
        Governor  governor,
        Treasury  treasuryContract
    ) {
        address deployer = msg.sender;
        vm.startBroadcast();

        // ── 1. 部署 GovToken ──────────────────────────────────
        govToken = new GovToken(deployer);
        console.log("GovToken deployed at:", address(govToken));

        // ── 2. 部署 Timelock（deployer 暂作所有角色）────────────
        address[] memory proposers  = new address[](1);
        address[] memory executors  = new address[](1);
        address[] memory cancellers = new address[](1);
        proposers[0]  = deployer;
        executors[0]  = deployer;
        cancellers[0] = deployer;

        timelockContract = new Timelock(
            TIMELOCK_DELAY,
            proposers,
            executors,
            cancellers
        );
        console.log("Timelock deployed at:", address(timelockContract));

        // ── 3. 部署 Governor ──────────────────────────────────
        governor = new Governor(
            govToken,
            timelockContract,
            VOTING_DELAY,
            VOTING_PERIOD,
            PROPOSAL_THRESHOLD,
            QUORUM_NUMERATOR
        );
        console.log("Governor deployed at:", address(governor));

        // ── 4. 部署 Treasury ──────────────────────────────────
        treasuryContract = new Treasury(address(timelockContract), deployer);
        console.log("Treasury deployed at:", address(treasuryContract));

        // ── 5. 更新 Timelock 角色：Governor 接管权限 ──────────
        timelockContract.grantRole(timelockContract.PROPOSER_ROLE(), address(governor));
        timelockContract.grantRole(timelockContract.EXECUTOR_ROLE(), address(governor));

        // ── 6. 去中心化：deployer 放弃 Timelock admin 权限 ────
        // 注意：生产环境才放弃，测试时保留方便调试
        // timelock.renounceRole(timelock.DEFAULT_ADMIN_ROLE(), deployer);

        // ── 7. 初始代币分发 ────────────────────────────────────
        // 实际项目会有复杂的 Vesting / Airdrop 机制
        // 这里演示简单分发
        govToken.mint(deployer, 100_000e18);

        vm.stopBroadcast();

        console.log("\n=== Deployment complete ===");
        console.log("Next steps:");
        console.log("1. Mint tokens to token holders");
        console.log("2. Holders call token.delegate(address) to activate voting power");
        console.log("3. Call governor.propose() to create a proposal");

        return (govToken, timelockContract, governor, treasuryContract);
    }
}
