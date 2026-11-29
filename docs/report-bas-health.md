# `report:bas` 与 `report:health` 报文样例

两条都是 agent → hub 的通知（不带 `id`），都是**整份替换**语义，但替换的是不同切片：

- `report:bas`：实例与声明的**完整快照**，事件驱动，用于部署对账；
- `report:health`：周期性**健康采样**，只带状态与动态指标，用于存活、历史和端点健康。

协议字段以 [channel-protocol.md](channel-protocol.md) 为准；本文只给完整报文和读法。

## 1. 什么时候发

| 消息 | 触发 |
|---|---|
| `report:bas` | 连接建立后、`report:now`、`service:start/stop/restart` 之后；**不周期发送** |
| `report:health` | hub 按 `<agent health-interval>` 下发，默认 300 秒，仅 07:00–22:00；连接后第一份要等一个周期；页面打开/请求上报时 hub 也可按需补一次 |
| `report:os` | 连接、`report:now`、实例动作后；OS/磁盘/代理版本等“家底” |

“上报”按钮对应 `report:now`，只发 `report:os` + `report:bas`，**不会**发 `report:health`。

## 2. `report:bas`

### 2.1 信封

```json
{
  "type": "report:bas",
  "at": "2026-11-29T18:00:00+08:00",
  "body": {
    "instances": [
      {
        "id": "platform.server1",
        "pid": 24680,
        "engine": "tomcat-server-11.0.24",
        "httpPort": 20001,
        "started": "2026-11-29T09:30:12+08:00",
        "webapps": [
          {
            "id": "7001",
            "uri": "gav://org.example:platform:war:1.2.3",
            "context": "/platform",
            "urls": ["/platform"]
          }
        ],
        "rssBytes": 734003200
      }
    ],
    "declared": [
      {
        "id": "platform.server1",
        "engine": "tomcat-server-11.0.24",
        "httpPort": 20001,
        "webapps": [
          {
            "uri": "gav://org.example:platform:war:1.2.3",
            "context": "/platform",
            "urls": ["/platform"]
          }
        ]
      },
      {
        "id": "portal.server1",
        "engine": "tomcat-server-11.0.24",
        "httpPort": 20002,
        "webapps": [
          {
            "uri": "gav://org.example:portal:war:2.1.0",
            "context": "/portal",
            "urls": ["/portal"]
          }
        ]
      }
    ]
  }
}
```

这个例子里：

- `platform.server1` 正在运行，所以同时出现在 `instances` 和 `declared`；
- `portal.server1` 在 `server.xml` 里声明了但没在跑，只出现在 `declared`；
- `instances[].webapps[]` 带 `id`，`declared[].webapps[]` 不带。

### 2.2 字段

| 字段 | 说明 |
|---|---|
| `instances[]` | **活着的**实例；来自 `servers/<实例>/server.info` |
| `instances[].id` | `farm.server` |
| `instances[].pid` | 实例进程 PID |
| `instances[].engine` | 容器类型和版本 |
| `instances[].httpPort` | 实例 HTTP 端口 |
| `instances[].started` | 启动时刻，带时区 |
| `instances[].webapps[]` | 本次启动加载的应用：`id/uri/context/urls` |
| `instances[].rssBytes` | 进程 RSS，可选；读不到就不出现 |
| `declared[]` | `server.xml` 声明的可操作实例；实例停止后仍在 |
| `declared[].httpPort` | 可选；`http=0` 动态分配且尚未确定时可能缺 |

### 2.3 怎么读

- `instances` 是运行事实，`declared` 是配置意图；按 `id` 合并：只出现在 `declared` 的就是停止。
- 部署对账用 `webapps[].uri`（版本）、`context`、`urls`、`httpPort` 与 hub 配置比较，
  得到 `restart` / `undelivered` / `unknown`；`report:health` 回答不了这些。
- `report:bas` 到达时 hub 会清掉当前 health 缓存，等下一份 `report:health` 再补；
  它不会清 OS 快照。

## 3. `report:health`

### 3.1 信封

```json
{
  "type": "report:health",
  "at": "2026-11-29T18:05:00+08:00",
  "body": {
    "servers": [
      {
        "id": "platform.server1",
        "state": "running",
        "rssBytes": 734003200
      },
      {
        "id": "portal.server1",
        "state": "stopped"
      }
    ],
    "proxy": {
      "available": true,
      "servers": [
        {
          "backend": "platform",
          "name": "s1",
          "addr": "10.0.0.11:8080",
          "status": "UP",
          "checkStatus": "L4OK",
          "lastChangeSeconds": 3600
        },
        {
          "backend": "platform",
          "name": "s2",
          "addr": "10.0.0.12:8080",
          "status": "DOWN",
          "checkStatus": "L4CON",
          "lastChangeSeconds": 120
        }
      ]
    },
    "cpu": {
      "cores": 16,
      "model": "Intel(R) Xeon(R) Gold 6248 CPU @ 2.50GHz",
      "load1": 0.82,
      "load5": 0.74,
      "load15": 0.68
    },
    "mem": {
      "total": 34359738368,
      "available": 17179869184
    },
    "micdn": {
      "active": true,
      "state": "active",
      "version": "0.4.3"
    },
    "proxyState": {
      "haproxy": {
        "active": true,
        "state": "active"
      }
    }
  }
}
```

- `servers` 只有 `id/state/rssBytes`，没有 pid、端口、started、webapps。
- `portal.server1` 虽然没在跑，但只要在 `server.xml` 里声明，就会以 `stopped` 出现。
- `proxy` 是本机 HAProxy stats socket 的后端状态，**按节点一份**，没有域名字段；同一 IP 上的多个端点共用这份数据。
- `proxy` 只在 `/var/lib/bas/proxy/haproxy.applied` 存在时出现；没应用代理的节点没有这个字段。

### 3.2 代理不可用

socket 不在或读不到时，只报可用性，不伪造后端：

```json
{
  "type": "report:health",
  "at": "2026-11-29T18:10:00+08:00",
  "body": {
    "servers": [
      {"id": "platform.server1", "state": "running"}
    ],
    "proxy": {
      "available": false
    },
    "cpu": {"cores": 16, "load1": 0.8, "load5": 0.7, "load15": 0.6},
    "mem": {"total": 34359738368, "available": 17179869184},
    "micdn": {"active": true, "state": "active"},
    "proxyState": {"haproxy": {"active": true, "state": "active"}}
  }
}
```

### 3.3 字段

| 字段 | 说明 |
|---|---|
| `servers[]` | 本机声明实例的状态投影：`id/state`，运行中可带 `rssBytes` |
| `servers[].state` | 只有 `running` / `stopped`，不猜 `error` |
| `proxy.available` | stats socket 是否可读 |
| `proxy.servers[]` | 后端 server：`backend/name/addr/status/checkStatus/lastChangeSeconds` |
| `cpu` | 核数、型号、1/5/15 分钟负载 |
| `mem` | 总内存、可用内存（字节） |
| `micdn` | 服务 active/state，装了的话带版本 |
| `proxyState` | HAProxy 服务 active/state |
| `truncated` | 可选；后端行超过 200 时截断 |

### 3.4 怎么读

- 用它判断实例是否还活着、内存水位、机器负载；历史按周期采样。
- `proxy` 用来看后端 UP/DOWN；单台 server DOWN 不升级为端点故障，全部 backend 无 UP 才算端点不可用。
- 它不能回答“运行版本/上下文是否与配置一致”——没有 `webapps` 和 `uri`。
- 它不会清 `report:bas` 快照；两份数据在 hub 里各存各的。

## 4. 对照与常见误用

| 问题 | 看哪条 |
|---|---|
| 实例是否在跑 / 内存多少 | `report:health.servers` |
| 进程 pid、端口、启动时间 | `report:bas.instances` |
| 跑的是哪个版本、上下文、urls | `report:bas.instances[].webapps` |
| 哪些实例声明了但没跑 | `report:bas.declared` 减去 `instances` |
| 是否需要重启才能生效 | `report:bas` 与 hub 配置对账 |
| 代理后端是否 UP | `report:health.proxy` |
| OS、磁盘、HAProxy 版本 | `report:os` |

常见误用：

- 点“上报”后等端点健康刷新——它只发 `report:os` + `report:bas`；
- 用 `report:health` 判断版本是否生效——health 没有 `uri`/`context`；
- 认为 `report:bas` 会周期刷新——它只在连接、手动上报、实例动作后发；
- 把 `report:health.servers` 当完整实例清单——它没有 pid/端口/webapps，停止实例的 `declared` 明细也不在；
- 把两次消息合并缓存——两者都是整份替换，本次没有的条目不能从上一份补。
