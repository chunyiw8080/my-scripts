# Docker Hub 标签查询脚本

`docker-tags.sh` 查询 Docker Hub **公开仓库当前保留的标签**。支持官方镜像和用户/组织仓库，无需运行 Docker。脚本的帮助、进度、警告和错误提示均为英文，本文为中文使用说明。

## 快速使用

克隆仓库后进入脚本目录：

```bash
git clone https://github.com/chunyiw8080/my-scripts.git
cd my-scripts/show-image-tags
```

依赖：Bash 3.2+、curl 7.66+、jq 1.6+、系统 awk。兼容 macOS 自带 Bash 及 Linux Bash。

```bash
# macOS 缺少 jq 时安装
brew install jq

# 默认表格输出，显示最近更新的 20 个标签
bash docker-tags.sh nginx

# 最近更新的 5 个标签
bash docker-tags.sh nginx -n 5

# 筛选标签前缀和平台，然后取最新 10 个
bash docker-tags.sh redis --prefix 7. --platform linux/amd64 -n 10

# 查询用户/组织的公开仓库
bash docker-tags.sh grafana/grafana -n 5

# 接受完整 Docker Hub 镜像路径（不带 tag/digest）
bash docker-tags.sh docker.io/library/ubuntu -n 5

# 导出所有标签名称 / JSON / TSV
bash docker-tags.sh nginx --all --format names > nginx-tags.txt
bash docker-tags.sh nginx --all --format json > nginx-tags.json
bash docker-tags.sh nginx --all --format tsv > nginx-tags.tsv

# 超时、重试、分页上限
bash docker-tags.sh nginx -n 10 --timeout 30 --retries 3 --max-pages 100

# 安静模式保留错误与数据变化警告
bash docker-tags.sh nginx -n 5 --format json --quiet

bash docker-tags.sh --help
```

Linux 缺少依赖时可通过发行版包管理器安装 `curl jq`。

## 行为与输出

- 默认 `--limit 20`，`--all` 与 `--limit` 互斥。
- 每页请求 100 个，显式指定 `ordering=last_updated`，按 API 最近更新时间降序读取；去重并应用过滤，凑够 N 个匹配标签即停止。`--all` 才会一直读取到末页。筛选条件较严格时，可能仍需读取很多页。对已读取数据检查时间顺序，异常时终止。
- “最新”按 `last_updated` 降序，包含小数秒；同一时间在已读取的标签中按名称排序；分页边界上的同时间标签由 API 决定顺序。缺失时间的标签排在最后。它不是最高语义版本，也不是原始发行日期。
- `--prefix` 为区分大小写的字面前缀，支持 `7.`、`1.28` 等；不会把 `.` 当作正则。
- `--platform linux/arm64` 同时匹配 `linux/arm64/v8`；指定变体时按完整变体匹配。
- `table` 和 `tsv` 列为标签、更新日期（`UPDATE_DATE`，UTC 日期，格式 `YYYY-MM-DD`）、大小 MiB、平台列表。大小取 API 的 `full_size`，不是所有架构的总下载量，也不是指定平台的精确镜像大小。平台列表排除 `unknown/unknown` 等非运行平台记录。
- `json` 输出标签对象数组，保留 API 元数据，附加归一化的 `platforms` 字段；`names` 每行一个原始标签名；`tsv` 含表头。
- 无匹配标签也成功退出：JSON 为 `[]`，names 为空，table/tsv 仅表头。
- stdout 只输出结果，进度和摘要写入 stderr，便于管道使用。

## 错误处理与边界

- 严格模式、参数校验、依赖检查、独立临时目录和退出清理。
- 连接超时 10 秒；单次请求超时默认 60 秒；curl 对支持的临时故障和 HTTP 429/5xx 按内置策略重试，支持 `Retry-After`。`--timeout` 不代表整个查询的总时限。
- 对 HTTP 401/403/404/429、无效 JSON、异常结构、循环分页和分页上限明确报错。分页 URL 必须属于同一仓库及固定 HTTPS 主机，不跟随 HTTP 重定向。
- 失败时非零退出，不向 stdout 输出已获取的部分标签；调用方应检查退出码。使用 `> file` 时 shell 仍会预先创建/清空目标文件。
- 错误退出为 1，Ctrl-C 为 130，SIGTERM 为 143。
- Docker Hub 对匿名请求有翻页深度限制。若 `--all` 或严格筛选触及限制，脚本会明确报错；完整深分页需带认证的查询，本版暂不支持。它不是仓库不存在的证据。
- 只支持公开仓库，不自动登录、不读取 Docker 凭据、不发送认证信息。curl 使用 `-q` 忽略用户 `.curlrc`，仍遵循标准代理环境变量。
- Docker Hub 没有为分页提供快照。查询期间推送/删除标签可能造成跨页重复或遗漏；检测到总数变化、重复或数量不符时会警告，但无法发现所有并发变更。
- 标签列表不是历史审计记录：不能恢复已删除标签，也不能查询同一标签过去指向的 digest。
- 当前使用与原命令一致、实测可用的 `https://registry.hub.docker.com/v2/repositories/{namespace}/{repository}/tags` 路径。官方文档列出的 `/v2/namespaces/...` 路径在本次公开仓库测试中返回 404，因此未采用；接口未来可能变化。

Docker 官方 API 文档：<https://docs.docker.com/reference/api/hub/latest/operations/ListRepositoryTags/>

## 验证

```bash
bash -n docker-tags.sh
python3 test_docker_tags.py
```

离线测试覆盖跨页全局排序、小数秒/空时间、去重、前缀和平台过滤、四种格式、非法参数、分页上限、HTTP/网络/JSON 失败、异常分页和失败时不输出部分结果。测试使用模拟 curl，不访问网络。

验证记录（2026-11-27）：

- 修正版 `nginx` 默认查询只读取第一页，成功显示最近更新的 20 个标签。
- Docker Hub 深分页的 HTTP 403 可能包含 `pagination offset too large for anonymous requests; sign in to page further`。脚本已为该限制提供专门的英文提示。
- 15 项离线回归测试通过，含凑够 N 个后停止翻页、匿名深分页提示和排序异常处理；Bash 语法检查通过。
