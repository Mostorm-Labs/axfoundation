# AX Foundation（软件基础能力体系）

**Mostorm-Labs 公司级软件工程标准**

AX Foundation 用于定义公司各软件产品共同遵循的工程规范、公共契约、工具边界与平台适配原则。

我们的目标不是强制所有产品使用同一种语言或框架，而是统一真正应该统一的部分：版本标识、仓库管理、构建与发布证据、软件分发、安装与更新安全、日志诊断、配置管理、运行时契约、安全以及兼容性。

## 当前状态

- 规范集：**v1.0 初始基线**
- 权威状态：**提案中，待工程评审与采纳**
- 适用范围：新软件项目，以及发生重大变更的存量项目
- 规范用语：**必须（MUST）**、**禁止（MUST NOT）**、**应该（SHOULD）**、**不应该（SHOULD NOT）**、**可以（MAY）**具有通常的规范性含义。

这些文档是初始工程基线，并不代表所有平台实现已经存在。平台约束和例外必须明确记录，不能隐藏在实现细节中。

## 规范目录

| 编号 | 规范 | 范围 |
|---|---|---|
| SF-00 | [软件基础能力章程](docs/SF-00-foundation-charter.md) | 目标、原则、治理与采用机制 |
| SF-01 | [软件版本管理规范](docs/SF-01-software-versioning.md) | 产品/构建/数据/协议版本与兼容策略 |
| SF-02 | [代码仓库管理规范](docs/SF-02-repository-standard.md) | 仓库结构、Git 工作流、评审与依赖管理 |
| SF-03 | [构建与 CI/CD 规范](docs/SF-03-build-and-cicd.md) | 可重复构建、流水线、制品与发布门禁 |
| SF-04 | [软件发布与分发规范](docs/SF-04-release-and-distribution.md) | 制品身份、Manifest、发布渠道、存储与灰度 |
| SF-05 | [软件安装与更新规范](docs/SF-05-installation-and-update.md) | 安装、下载、更新、恢复与回滚 |
| SF-06 | [日志与诊断规范](docs/SF-06-logging-and-diagnostics.md) | 结构化日志、崩溃信息、健康检查与诊断包 |
| SF-07 | [配置管理规范](docs/SF-07-configuration-management.md) | 配置来源、Schema、优先级、密钥与迁移 |
| SF-08 | [运行时基础能力规范](docs/SF-08-runtime-foundation.md) | 生命周期、存储、网络、IPC 与平台适配 |
| SF-09 | [安全与身份规范](docs/SF-09-security-and-identity.md) | 设备身份、信任、授权、密钥与软件完整性 |
| SF-10 | [兼容性与测试规范](docs/SF-10-compatibility-and-testing.md) | 兼容矩阵、测试策略、黄金样本与发布证据 |

## 推荐阅读顺序

1. SF-00：理解范围与治理方式。
2. SF-01、SF-10：在实现前明确兼容性承诺。
3. SF-02、SF-03：建立研发与构建工作流。
4. SF-04、SF-05：定义软件如何交付与安全更新。
5. SF-06 至 SF-09：定义运行、诊断与安全契约。

## 采用方式

每个产品应创建一份**基础规范采用记录（Foundation Adoption Record）**，明确：
- 适用规范及其实施状态；
- 平台、架构、分发模式与部署环境；
- 选用的工具及平台适配器；
- 偏离项、原因、风险负责人及复审日期；
- 必要检查项的证据链接。

项目可以分阶段采用规范。偏离强制要求必须经过明确批准；不记录原因而直接忽略 MUST 要求，不属于可接受的偏离。

[Windows 接收端参考实践](docs/profiles/windows-receiver.md)提供从版本分配、启动兼容到日志和配置的采用示例与验证场景。

## 仓库定位

本仓库首先沉淀标准和契约。只有在相关契约完成评审，并至少在一个真实产品中得到验证后，才逐步增加可复用代码、CI 模板、Schema 和工具。本仓库当前不是一个已经实现的通用运行时 SDK。
# axfoundation
Software Foundation

- [Windows 大屏远程开发工具](windows-remote-dev/README.md)
- [Windows 实机验证记录](windows-remote-dev/VALIDATION.md)
