# my-scripts

这里收集了我自用的各类实用脚本，每类脚本放在一个独立目录中。

## 脚本索引

### [kubernetes-log-statistic](./kubernetes-log-statistic/)：统计 Kubernetes 日志量

按命名空间、工作负载或 Pod 统计指定时间段内的日志行数和字节数。支持同时查看同一命名空间下的多个工作负载或 Pod，方便找出日志量较大的服务。

### [show-image-tags](./show-image-tags/)：查询 Docker Hub 镜像标签

查看 Docker Hub 公开仓库中最近更新的镜像标签，支持按标签前缀和运行平台筛选，也可以导出为 JSON 或 TSV。无需启动 Docker。

### [windows-memory-test](./windows-memory-test/)：测试 Windows 内存与数据完整性

反复写入并读回内存，同时模拟安装包读取、解压、写盘和回读，检查各阶段的数据是否一致。脚本会自行生成测试数据，无需准备安装包。
