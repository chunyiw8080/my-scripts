# Kubernetes 日志量统计

`kubernetes-log-stats.sh` 用于按命名空间、Deployment、StatefulSet、DaemonSet 或 Pod 统计近期 stdout/stderr 日志量，每次仅允许查询一个命名空间，同一命名空间内支持同时指定多个工作负载或 Pod 名称。所有运行提示均为英文。

脚本仅调用 Kubernetes 查询和日志读取接口，不修改集群资源。日志以固定大小的数据块流式计数，不写入日志文件，也不把全部日志加载到内存。

## 环境要求

- Bash 3.2 及以上、Python 3.6 及以上、`kubectl`。
- 已配置目标集群访问凭据；使用当前 `kubectl` context。
- 具备目标资源、Pod 和 `pods/log` 的读取权限。
- Deployment 还需要读取命名空间内 ReplicaSet；namespace 类型需要读取目标 Namespace。

## 参数

| 参数 | 含义 |
| --- | --- |
| `-t, --type` | 必填：`namespace`、`deployment`、`statefulset`、`daemonset`、`pod` |
| `-n, --name` | 必填：namespace 类型仅允许一个名称；工作负载或 Pod 支持多个名称，可空格分隔、逗号分隔或重复使用 `-n` |
| `-N, --namespace` | 工作负载或 Pod 所在命名空间；未填写时使用当前 context 的命名空间，未配置则使用 `default` |
| `-s, --seconds` | 回溯秒数，默认 `300`，正整数 |
| `--limit-bytes` | 可选：限制每个容器日志响应的字节数，正整数；启用后结果可能截断 |
| `--request-timeout` | 单次 Kubernetes 请求超时秒数，默认 `30` |
| `-h, --help` | 查看英文帮助 |

`-t namespace` 时，`-n` 只能填写一个命名空间名称，不使用 `-N`；指定多个不同命名空间会在查询前报错。其他类型下，所有名称都位于 `-N` 指定的同一命名空间；不同类型需要分别执行。多个名称会去重。

旧脚本 `namespace-log-volume.sh` 已重命名，旧位置参数用法不再适用。

## 使用示例

```bash
cd kubernetes-log-statistic
chmod +x kubernetes-log-stats.sh
kubectl config current-context

# 整个命名空间，过去 300 秒
./kubernetes-log-stats.sh -t namespace -n cpaas-system -s 300

# 多个 Deployment
./kubernetes-log-stats.sh -t deployment -n frontend auth-controller2 -N cpaas-system -s 300

# 名称也可以逗号分隔，或重复使用 -n
./kubernetes-log-stats.sh -t deployment -n frontend,auth-controller2 -N cpaas-system -s 60
./kubernetes-log-stats.sh -t deployment -n frontend -n auth-controller2 -N cpaas-system -s 60

# StatefulSet、DaemonSet、Pod：将名称替换为实际资源名
./kubernetes-log-stats.sh -t statefulset -n razor -N cpaas-system -s 60
./kubernetes-log-stats.sh -t daemonset -n your-daemonset -N cpaas-system -s 60
./kubernetes-log-stats.sh -t pod -n your-pod-a your-pod-b -N cpaas-system -s 60

# 日志量较大时，限制每个容器响应约 1 MiB
./kubernetes-log-stats.sh -t namespace -n cpaas-system -s 30 --limit-bytes 1048576
```

## 资源匹配规则

- Namespace：读取该命名空间内当前所有 Pod 的普通容器。
- Deployment：根据控制器 UID 查找所属 ReplicaSet，再查找所属 Pod，包含滚动更新时仍存在的旧 ReplicaSet 下的 Pod。
- StatefulSet、DaemonSet：根据控制器 UID 查找直接所属 Pod。
- Pod：读取指定 Pod 的普通容器。

匹配不依赖 Pod 名称前缀，也不会将仅标签相同的其他控制器的 Pod 纳入统计。多副本会分别列出，并汇总到指定目标。

## 输出说明

表格列顺序为 `STATUS LINES BYTES POD CONTAINER`，不再重复显示命名空间列；命名空间统一显示在开头的 `Namespace` 提示中。表格使用空格对齐：先根据目标 Pod 元数据确定 `POD` 列宽；`STATUS`、`LINES`、`BYTES` 分别预留 7、12、16 个字符，数字右对齐。Python 以 `-u` 无缓冲模式启动，每完成一个容器的统计就立即输出一行并刷新 stdout，无需等待其他容器；失败行也立即显示。最后显示各目标和总汇总。准备期间显示 `Collecting log statistics...`。不缓存原始日志或全部统计行。

- `OK`：成功读取。
- `LIMITED`：成功读取，但配置了字节上限，数据可能不完整；即使未达到上限也会保守地标记。
- `ERROR`：读取失败，日志行数和字节数显示为 `-`，不计入总量。
- `Total lines / Total bytes / Total KiB`：成功读取部分的总量，1 KiB = 1024 字节。
- `Average lines/second / Average KiB/second`：总量除以 `-s` 指定的秒数。
- `Failed reads/targets`：容器日志读取失败和目标查询失败的合计次数。

按换行符统计行数；末尾没有换行符的非空片段也计为一行。字节数是 `kubectl logs` 实际返回内容的字节数，不包含脚本自行添加的时间戳或前缀，不等于压缩后网络传输量。启用字节限制时，响应可能切断完整日志行，因此行数也只是所读片段的统计。

读取失败会明确打印错误，不能当作零日志。一个目标失败后仍会继续处理其他目标。不存在的资源会报错，存在但没有普通容器的目标会显示提示。

| 退出码 | 含义 |
| --- | --- |
| `0` | 统计完成；仍需留意字节限制或无匹配容器提示 |
| `1` | 依赖、上下文或其他初始化/执行错误 |
| `2` | 参数错误，或部分目标查询/容器日志读取失败、统计不完整 |
| `130` | 用户中断 |

## 大日志量下的资源开销

新版不再将原始日志写入临时文件。每次只读取一个容器，日志计数使用 64 KiB 数据块；即使单行日志特别大，也不会缓存整行。标准错误输出持续排空，只保留末尾最多 64 KiB，避免错误管道阻塞或错误文本无限增长。

这限制了脚本自身的日志缓冲大小，并不意味着整个进程只占用 64 KiB：Python、kubectl 和资源元数据仍占用内存。元数据查询结果保存在内存中，开销随命名空间内 Pod、ReplicaSet 和容器数量增长。

读取日志仍会产生 kubelet/API Server 的处理开销、节点磁盘读取和网络流量。建议：

1. 先用 `-s 30` 或 `-s 60` 的短窗口，定位到具体工作负载后再扩大范围。
2. 优先读取指定工作负载，避免频繁扫描整个命名空间。
3. 保持默认逐容器顺序读取，避免大量并发请求。
4. 必要时使用 `--limit-bytes` 限制每个容器的响应量。kubectl 可能返回略多于该值的数据；限制响应量并不能保证节点扫描日志的开销按比例下降。
5. 长期观察建议使用现有日志平台或监控指标，避免高频运行全量扫描。

字节限制可能导致统计结果低于完整日志量；此时速率也应视为读取部分的平均值，不能据此判定业务日志量很低。

## 统计边界

- 容器依次读取，各容器的回溯窗口略有偏差，不是严格对齐的统一时间窗口。
- 仅包含当前普通容器实例保留的 stdout/stderr，不包含初始化容器、临时调试容器、已删除 Pod 或仅写入文件的应用日志。
- 不额外读取 `--previous`；容器重启、日志轮转均可能造成历史缺失。
- Pod 在查询后被删除或容器尚未启动，可能导致读取失败；资源滚动更新时查询结果也可能发生变化。
- 多行日志可能被 Vector 合并成一个事件，行数不一定等于 Vector 事件数。
- 速率是时间窗口平均值，不是实时吞吐量，也不是端到端传输延迟。
- 日志产出量低和转发延迟可能同时存在。确认延迟需用同一条日志对照源端时间、转发环节观察时间、接收端到达时间和可查询时间。

## 验证情况

已通过 Bash 语法检查及模拟测试，覆盖多名称去重、控制器 UID 过滤、Deployment 新旧 ReplicaSet、UTF-8 字节数、超长日志行、末尾无换行符、部分读取失败后继续、字节限制标记和非法参数。

已在实际 Kubernetes 环境中以只读方式验证 Namespace、多个 Deployment、StatefulSet、DaemonSet、Pod 五种类型，以及单容器字节限制参数。通过 SSH 标准输入运行脚本，未在远端保存脚本或日志文件，未修改 Kubernetes 资源或远端配置。

已验证单命名空间约束（空格、逗号及重复 `-n` 传入多个命名空间均拒绝），以及新列顺序和不同长度内容的对齐；同一命名空间内的多工作负载查询仍保留。

## 确认输出版本

启动时应看到 `Version: 2026.11.28.1 (unbuffered per-container output)`。若没有该提示，请检查实际执行文件的路径并更新脚本。

表格行以“容器”为单位输出；单个容器需要先读取完指定时间窗口的日志才能得到该行结果。Pod 元数据查询期间以及单个容器读取期间，可能短暂没有新行。如果通过命令替换（如 `result=$(...)`）、其他会缓冲输出的程序或任务平台收集结果，外部程序仍可能延迟显示；脚本的 `-u` 和显式刷新只控制自身输出。

无缓冲版本已在测试环境实测：回溯 300 秒，125 个容器全部读取成功；通过 SSH stdout 接收端逐行记录时间，第 1 行约 3.08 秒到达，第 25 行约 9.23 秒，第 100 行约 18.10 秒，最终汇总约 21.78 秒到达，确认结果在运行过程中逐步输出。这些时间仅代表该次测试。
