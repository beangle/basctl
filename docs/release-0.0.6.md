# Release 0.0.6

发布日期：2026-11-30
计划 tag：`v0.0.6`

本版本把代理引擎收敛到 HAProxy，并让 basagent 通过 HAProxy stats socket
上报每个后端 server 的健康状态；同时补上 micdn 版本上报。

## 代理引擎收敛到 HAProxy

- 移除 nginx 支持：不再发现 nginx 配置、不再执行 `nginx -t`、不再生成
  `config/nginx.conf` 或分文件的证书/私钥，也不再授权
  `basproxy-apply@nginx.service`。
- `basctl proxy apply/status` 的 `--engine` 只接受 `haproxy`；
  `proxy:apply` 收到其他 engine 返回 `bad-request: engine must be haproxy`。
- `report:os` 的 `proxy` / `proxyState` 只保留 `haproxy`，不再带 `nginx` 键。
- 存量的 `cfg_endpoints.engine='nginx'` 不会被静默改写：bashub 的渲染、下载
  bundle、应用代理都会明确报错，需要先把该 endpoint 的 engine 改为 `haproxy`
  再重新应用。旧 nginx 配置不再由 basctl 覆盖；节点上已有的 nginx 进程和
  `/etc/nginx` 文件不会自动删除或改写，需要运维自行迁移到 HAProxy。
- `/etc/sudoers.d/basproxy` 只保留 `basproxy-apply@haproxy.service`；
  升级后应确认旧的 nginx 行已移除。

## 端点后端健康

生成的 `haproxy.cfg` 增加只读 stats socket：

```text
stats socket /run/haproxy-bas.sock mode 660 level user user bas group beangle
```

`report:health` 增加 `proxy`：

```json
{
  "available": true,
  "servers": [
    {"backend": "app", "name": "s1", "addr": "10.0.0.11:8080",
     "status": "UP", "checkStatus": "L4OK", "lastChangeSeconds": 3600}
  ]
}
```

- 本机没有应用代理时不带 `proxy`；应用过但 socket 缺失/读不到时
  `available:false`，控制台显示「统计不可用」。
- agent 只发 `show stat` / `show servers state` 等只读查询，不执行任何会改变代理状态的命令；
  取不到的字段不伪造。
- 单个 server 的指标只保留 `status` / `checkStatus` / `lastChangeSeconds`，
  不采集流量、队列或速率。
- 配套 bashub 0.0.9 保存每个 `(project, 节点 IP)` 的最新快照，并在项目详情、
  在线节点和手机项目概览展示 `x/y 后端 UP`；旧 hub 会忽略 `proxy` 字段。
  旧代理 bundle 没有 stats socket，需要重新应用一次代理才会出现数据。
- 手工维护 HAProxy 的节点不经过 `proxy:apply`：`touch` 一个空的
  `/var/lib/bas/proxy/haproxy.applied`（`bas:beangle 0600`）即可让 agent 上报。
  该文件只表示“已应用”，不携带 endpoint 名；旧的 `haproxy.endpoint` 是临时请求文件，
  不再作为健康标记，升级时直接删除或改名为 `haproxy.applied`。

## micdn 版本

`report:os` / `report:health` 的 `micdn` 增加 `version`，读取
`micdn --version` 的 `Micdn <version>`；没装或读不到时留空。

## 磁盘监控

`report:os.disk` 不再上报 `/boot` 及 `/boot/*` 挂载点，避免系统启动分区挤占业务容量视图。

## 升级

1. 检查存量 endpoint：`engine='nginx'` 的先改为 `haproxy`，再升级；
2. 安装 basctl/basagent 0.0.6 RPM/DEB 或更新 AUR 包；
3. `systemctl daemon-reload && systemctl restart basagent`；
4. 确认 `/etc/sudoers.d/basproxy` 只授权
   `basproxy-apply@haproxy.service`，没有 nginx 行；
5. 重新应用一次代理，生成新的 `haproxy.cfg`（包含 stats socket）；手工维护 HAProxy 的
   节点 `touch /var/lib/bas/proxy/haproxy.applied`（空文件，`bas:beangle 0600`）；
6. 验证版本：

   ```sh
   basctl version
   basagent version
   ```

## 验证

```text
dub test：158 passed
release 构建：通过
basctl version：basctl 0.0.6
basagent version：basagent 0.0.6
```
