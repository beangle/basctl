/* Copyright (C) 2023 Beangle
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 *
 * This program is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 * GNU General Public License for more details.
 *
 * You should have received a copy of the GNU General Public License
 * along with this program.  If not, see <https://www.gnu.org/licenses/>.
 */

/**
 * `basctl start` / `basctl stop`：按 farm 准备并拉起/停止实例，同时维护实例运行信息。
 *
 * 启动沿用 bas「按 farm 启动」的语义，进程本身交给 jstart：
 *
 *  1. 从 `conf/server.xml` 选出匹配的本机 `<server>`（farm 名 / `farm.server` / `all`）；
 *  2. 定端口并写下第一段运行信息：`<server http>` 有值就用它，为 `0`（或缺省）时在
 *     `--port-range` 区间内分配一个空闲端口（见 {@link bas.portalloc}）；随后写
 *     `servers/<name>/server.info`（不含 pid，兼作端口预留，见 {@link bas.serverinfo}）；
 *  3. 逐个解析 webapp（沿用 `make`/`resolve` 的语义），为每个 `<server>` 生成一份
 *     launch spec `servers/<farm.server>/launch.jstart`——一个 `<server>` 一个 JVM：
 *     `type="tomcat-server"` 时每个 webapp 一段 `[subapp <id>]`（各自 docBase 与 `libs`，
 *     依赖互不串味），`tomcat` / `undertow` / `jetty` 时写单应用 `[app] entry`（只允许一个 webapp）；
 *  4. `jstart resolve <spec>` 校验 spec 与依赖齐备；
 *  5. 后台 `jstart run <spec>`：jstart 先运行 `[engine] init`（按引擎 `type` 写成对应的
 *     `make tomcat-server` / `make tomcat` / `make undertow` / `make jetty`）→ 它准备容器
 *     环境并写出最终启动命令，jstart 再 exec；确认存活后把 pid 补进运行信息。
 *
 * 实例目录沿用 `servers/<farm.server>`——spec 里写 `[app] base = $BAS_HOME/servers`
 * 加 `[app] instance = <farm.server>`，jstart 的直接组件目录就是它；`logs/console.out`
 * 也与既有布局一致。运行信息把 pid、实际端口、webapp 与对外 url 集中在一份文件里，
 * `status` 读它（见 docs/server-info.md）。
 *
 * `stop` 不再委托 `jstart stop`：pid 就在运行信息里，默认 SIGTERM 并按 `--timeout` 等待，
 * `--force` 才直接 SIGKILL。
 *
 * `basctl make <pattern>` 复用同一套准备流程（{@link prepareServer}），只生成 spec 并
 * `jstart resolve`，不起进程、不写运行信息。
 */
module bas.starter;

import bas.artifact : isMavenCoord, parseArtifact, toArtifact;
import bas.config;
import bas.fsutil : linkIfMissing, mkdirPrivate, removeTree;
import bas.jstart : jstartAvailable, jstartCommand;
import bas.logs : consoleLog, plainName, readTail;
import bas.net : canBindPort, localAddresses;
import bas.portalloc : PortRange, defaultPortRange, defaultPortRangeText, parsePortRange, reservePort;
import bas.resolver : resolveArtifact, resolveWebapps;
import bas.serverinfo : ServerInfo, WebappInfo, instancePid, liveInstancePid, liveInstances,
  localIsoTimestamp, readInstanceInfo, removeInstanceInfo, writeInstanceInfo;
import bas.serverstatus : instanceProcessIds, listeningProcessIds, pidLooksLikeInstance, processRunning,
  rollLog, signalProcess;
import bas.spec : SubappSpec, basctlExecutable, engineInitCommand, renderLaunchSpec, shellQuote;

import core.thread : Thread;
import core.time : MonoTime, msecs;

import std.algorithm : canFind, map, sort;
import std.array : join, split;
import std.conv : to;
import std.datetime.systime : Clock;
import std.file : exists, mkdirRecurse, readText, remove, write;
import std.format : format;
import std.path : absolutePath, buildPath, dirName;
import std.process : Config, environment, execute;
import std.stdio : stderr, writeln;
import std.string : startsWith, strip;
import std.typecons : Nullable, nullable;

/** 启动就绪等待：进程存活且 HTTP 端口开始 LISTEN 才算成功。 */
private enum startupReadyTimeoutMs = 30000;
private enum startupPollMs = 250;

/// 只输出超过该值的阶段，避免正常启动刷屏。
private enum slowPhaseMs = 500;

private long elapsedMs(MonoTime started) {
  return (MonoTime.currTime - started).total!"msecs";
}

/// 阶段耗时超过阈值时才打印，保留定位慢启动的信息。
private void reportSlow(string instance, string phase, MonoTime started) {
  auto ms = elapsedMs(started);
  if (ms >= slowPhaseMs)
    writeln(format!"[timing] %s: %s %dms"(instance, phase, ms));
}

/** `service:*` 失败详情上限：完整日志仍由 `log:read` 提供。 */
private enum maxServiceDetailBytes = 8 * 1024;
private enum maxServiceLogLines = 100;
private enum maxServiceLogLineBytes = 1000;

/** 实例 launch spec 文件名；与 `engine-subapps.jstart` 等 jstart 固定约定分开。 */
private enum launchSpecFile = "launch.jstart";

/** `stop` 默认等进程退出的秒数（与 jstart 的历史缺省一致）。 */
enum defaultStopTimeoutSec = 15;

/**
 * `basctl start [server.xml] <farm|server|all> [--port-range=<from>-<to>]`：分配端口、写运行
 * 信息、生成 spec、resolve，然后后台启动。
 *
 * 每个未运行的实例启动前都会删除 `servers/<name>`，从引擎到 webapps 全部重新生成；
 * 任一实例准备失败只跳过该实例（写 `servers/<name>/error`，并撤销它的端口预留），其余照常启动。
 */
int runStart(string configFile, string[] rest) {
  auto range = defaultPortRange;
  auto pattern = startPattern(rest, range);
  if (pattern.isNull)
    return 1;
  if (!exists(configFile)) {
    stderr.writeln("Cannot find config file " ~ configFile);
    return 1;
  }
  auto container = parseServerXmlFile(configFile);
  auto basHome = dirName(dirName(absolutePath(configFile)));
  auto servers = localServers(container, pattern.get);
  if (!servers.length) {
    stderr.writeln("No local server matches " ~ pattern.get);
    return 1;
  }
  return startServers(container, basHome, servers, range);
}

/** 等待进程存活并开始监听端口；只以实际 LISTEN 为准，避免“刚 spawn 就报 started”。 */
private bool waitForStartup(int pid, ushort port, int timeoutMs) {
  auto deadline = MonoTime.currTime + msecs(timeoutMs);
  while (MonoTime.currTime < deadline) {
    if (!processRunning(pid))
      return false;
    if (port > 0) {
      auto listeners = listeningProcessIds(port);
      if (listeners.canFind(pid))
        return true;
      // /proc 不可读时退回“端口已被占用”的判断；仍然要求进程存活。
      if (listeners.length == 0 && !canBindPort("", port))
        return true;
    }
    Thread.sleep(msecs(startupPollMs));
  }
  return false;
}

/**
 * 启动一组已经选好的本机实例；命令行与通道的 `service:start` 共用这一段。
 */
private int startServers(Container container, string basHome, Server[] servers,
    PortRange range) {
  if (!jstartAvailable()) {
    stderr.writeln("Cannot start instances: jstart was not found.");
    stderr.writeln("  Install jstart or set beangle_jstart=/path/to/jstart.");
    stderr.writeln("  Check with: basctl doctor <server.xml>");
    return 1;
  }
  applyEngineDefaults(container, servers);
  auto startedAt = localIsoTimestamp(Clock.currTime());
  // 上一次准备的 error 文件不能留到这一次失败时展示，否则会把旧版本/旧依赖误报成当前错误。
  foreach (server; servers) {
    auto errorFile = buildPath(basHome, "servers", server.qualifiedName, "error");
    if (exists(errorFile))
      remove(errorFile);
  }

  // 1. 先准备（分配端口 + 写运行信息 + 生成 spec + resolve），失败不启动，多个实例不会半启动
  PreparedServer[] prepared;
  int alreadyRunning, failed;
  foreach (server; servers) {
    auto pid = liveInstancePid(basHome, server.qualifiedName);
    if (!pid.isNull) {
      writeln(server.qualifiedName ~ " appears to still be running with PID " ~ pid.get.to!string
          ~ ". Start skipped.");
      alreadyRunning++;
      continue;
    }
    auto serverDir = buildPath(basHome, "servers", server.qualifiedName);
    // server.info 可能丢了但进程还在；先按命令行找残留进程，避免删除正在使用的目录。
    auto stale = instanceProcessIds(server.qualifiedName, serverDir);
    if (stale.length) {
      writeln(server.qualifiedName ~ " still has process(es) "
          ~ stale.map!(p => p.to!string).join(", ") ~ ". Start skipped.");
      alreadyRunning++;
      continue;
    }
    // 每次真正启动都从空的实例目录重建：引擎、webapps、运行信息全部重新生成。
    auto phase = MonoTime.currTime;
    removeTree(serverDir);
    auto info = reserveInstance(basHome, container, server, range, startedAt);
    reportSlow(server.qualifiedName, "cleanup+reserve", phase);
    if (info.isNull) {
      failed++;
      continue;
    }
    phase = MonoTime.currTime;
    auto spec = prepareServer(basHome, container, server);
    reportSlow(server.qualifiedName, "prepare", phase);
    if (spec.isNull) {
      // 端口预留随失败的准备一起撤销，否则这个端口会被永久算作占用
      removeInstanceInfo(basHome, server.qualifiedName);
      failed++;
      continue;
    }
    prepared ~= PreparedServer(server, spec.get, info.get);
  }
  if (!prepared.length) {
    // 目标都已在运行（幂等重入）：视为成功；否则是准备失败
    if (!failed && alreadyRunning == servers.length)
      return 0;
    stderr.writeln("No instance was prepared; nothing started.");
    return 1;
  }

  // 2. 后台启动，再统一确认存活并补写 pid
  int[] pids;
  foreach (ref p; prepared) {
    auto phase = MonoTime.currTime;
    prepareLog(basHome, p.server);
    pids ~= launchBackground(p.spec, consoleLog(basHome, p.server), repoArgsFor(container, p.server));
    reportSlow(p.server.qualifiedName, "launch", phase);
  }

  int started;
  foreach (i, ref p; prepared) {
    if (pids[i] > 0 && waitForStartup(pids[i], p.info.httpPort, startupReadyTimeoutMs)) {
      p.info.pid = pids[i];
      writeInstanceInfo(basHome, p.server.qualifiedName, p.info);
      writeln(format!"%s started (pid=%s, port=%s, log=%s)"(p.server.qualifiedName, pids[i],
          p.info.httpPort, consoleLog(basHome, p.server)));
      started++;
    } else {
      // 起不来的实例不留运行信息，否则端口会被算作占用、status 也看不到真相
      removeInstanceInfo(basHome, p.server.qualifiedName);
      stderr.writeln(p.server.qualifiedName ~ " failed to start, see " ~ consoleLog(basHome, p.server));
      printLogTail(consoleLog(basHome, p.server));
    }
  }
  writeln(started, " servers started.");
  return started == prepared.length && !failed ? 0 : 1;
}

/**
 * `start` 的位置参数与选项：`<farm|server|all>`、`--port-range=<from>-<to>`；
 * 给错即为空。
 */
private Nullable!string startPattern(const(string)[] args, ref PortRange range) {
  string pattern;
  foreach (arg; args) {
    if (arg.startsWith("--port-range=")) {
      try
        range = parsePortRange(arg["--port-range=".length .. $]);
      catch (Exception e) {
        stderr.writeln(e.msg);
        return Nullable!string.init;
      }
    } else if (arg.startsWith("-")) {
      stderr.writeln("Unknown option " ~ arg);
      return Nullable!string.init;
    } else if (!pattern.length)
      pattern = arg;
    else {
      stderr.writeln("Too many arguments: " ~ arg);
      return Nullable!string.init;
    }
  }
  if (!pattern.length) {
    startUsage();
    return Nullable!string.init;
  }
  return nullable(pattern);
}

/** `start` 的用法。 */
private void startUsage() {
  stderr.writeln("Usage: basctl start [server.xml] <farm|server|all> [--port-range=<from>-<to>]");
  stderr.writeln("  <server http=\"0\"> (or no http attribute) gets a free port from the range");
  stderr.writeln("  (default " ~ defaultPortRangeText ~ "), recorded in servers/<name>/server.info.");
  stderr.writeln("  with BAS_PRINCIPAL/BAS_TOKEN the host/instance snapshot is pushed once (best effort;");
  stderr.writeln("  see docs/channel-protocol.md).");
}

/**
 * `basctl make [server.xml] <farm|server|all>`：只准备不启动。
 *
 * 与 `start` 共用选实例、引擎默认与 {@link prepareServer}，逐个生成
 * `servers/<name>/launch.jstart` 并 `jstart resolve`（把依赖抓到本地库）；不写 pid、不起进程，
 * 启动交给 `start`。适合离线预取与启动前巡检。
 */
int runMake(string configFile, string pattern) {
  if (!exists(configFile)) {
    stderr.writeln("Cannot find config file " ~ configFile);
    return 1;
  }
  auto container = parseServerXmlFile(configFile);
  auto basHome = dirName(dirName(absolutePath(configFile)));
  auto servers = localServers(container, pattern);
  if (!servers.length) {
    stderr.writeln("No local server matches " ~ pattern);
    return 1;
  }
  applyEngineDefaults(container, servers);

  int prepared, failed;
  foreach (server; servers) {
    if (prepareServer(basHome, container, server).isNull)
      failed++;
    else
      prepared++;
  }
  writeln(prepared, " servers prepared", failed ? format!", %s failed"(failed) : "", ".");
  return failed ? 1 : 0;
}

/** 给选中的 server 所引用的引擎补齐 bas 默认（每个引擎一次）。 */
private void applyEngineDefaults(Container container, const(Server)[] servers) {
  Engine[] engines;
  foreach (farm; container.farms)
    foreach (server; farm.servers)
      if (servers.canFind(server) && !engines.canFind(farm.engine))
        engines ~= farm.engine;
  foreach (engine; engines)
    applyEngineDefault(container, engine);
}

/** 一次 autostart 的结果；dry-run 只填 planned。 */
struct AutostartResult {
  bool ok = true;
  string[] planned;
  string[] started;
  string[] skipped;
  string[] failed;
}

/** 启动前检查全部 wait-for；超时返回 false。 */
private bool waitForCondition(scope bool delegate() ready, uint timeoutSec, uint intervalSec) {
  auto attempts = timeoutSec / intervalSec + 1;
  foreach (i; 0 .. attempts) {
    if (ready())
      return true;
    if (i + 1 < attempts)
      Thread.sleep(msecs(intervalSec * 1000));
  }
  return false;
}

private bool probeHttp(string url) {
  auto result = execute(["curl", "-fsS", "--max-time", "3", "-o", "/dev/null", url]);
  return result.status == 0;
}

private bool probeTcp(string target) {
  // curl 的 telnet:// 只做 TCP 连接；没有 nc 也不会依赖额外工具。
  auto result = execute(["curl", "-sS", "--max-time", "3", "telnet://" ~ target]);
  return result.status == 0;
}

/** 启动后等本实例的 HTTP 端口监听；没有端口或读不到 info 时不阻塞。 */
private bool waitForInstancePort(string basHome, string instance) {
  auto info = readInstanceInfo(basHome, instance);
  if (info.isNull || info.get.httpPort == 0)
    return true;
  auto target = "127.0.0.1:" ~ info.get.httpPort.to!string;
  return waitForCondition(() => probeTcp(target), 30, 1);
}

/**
 * 按 `<auto-start>` 逐个启动本机节点。
 *
 * - 只处理本机 server，并且只处理存在 `<auto-start>` 的节点；
 * - `wait-for ref` 同时是本地拓扑边，引用必须存在且在本机；
 * - 所有节点串行启动，不并发；没有选中节点返回空成功。
 */
AutostartResult autoStart(Container container, string basHome, bool dryRun = false) {
  AutostartResult result;
  Server[] allLocal = localServers(container, "all");
  Server[string] localByName;
  foreach (server; allLocal)
    localByName[server.qualifiedName] = server;

  Server[] selected;
  foreach (server; allLocal)
    if (server.autoStart !is null)
      selected ~= server;
  sort!((a, b) => a.qualifiedName < b.qualifiedName)(selected);

  size_t[string] index;
  foreach (i, server; selected)
    index[server.qualifiedName] = i;

  size_t[][] deps = new size_t[][](selected.length);
  size_t[] indegree = new size_t[](selected.length);
  foreach (i, server; selected) {
    foreach (wait; server.autoStart.waits) {
      if (wait.refName.length == 0)
        continue;
      if ((wait.refName in localByName) is null)
        throw new Exception("autostart: wait-for ref is not a local server: " ~ wait.refName);
      if (auto target = wait.refName in index) {
        deps[i] ~= *target;
        indegree[i]++;
      }
    }
  }

  bool[] done = new bool[](selected.length);
  size_t[] order;
  while (order.length < selected.length) {
    size_t pick = size_t.max;
    foreach (i, server; selected) {
      if (done[i] || indegree[i] != 0)
        continue;
      if (pick == size_t.max || server.qualifiedName < selected[pick].qualifiedName)
        pick = i;
    }
    if (pick == size_t.max)
      throw new Exception("autostart: cycle in wait-for refs");
    done[pick] = true;
    order ~= pick;
    foreach (i; 0 .. selected.length)
      if (deps[i].canFind(pick))
        indegree[i]--;
  }

  foreach (i; order) {
    auto server = selected[i];
    if (dryRun) {
      writeln("would start " ~ server.qualifiedName);
      result.planned ~= server.qualifiedName;
      continue;
    }

    bool waitsOk = true;
    foreach (wait; server.autoStart.waits) {
      bool ready;
      if (wait.refName.length) {
        ready = waitForCondition(() => !liveInstancePid(basHome, wait.refName).isNull,
            wait.timeoutSec, wait.intervalSec);
      } else if (wait.url.length) {
        ready = waitForCondition(() => probeHttp(wait.url), wait.timeoutSec, wait.intervalSec);
      } else {
        ready = waitForCondition(() => probeTcp(wait.tcp), wait.timeoutSec, wait.intervalSec);
      }
      if (!ready) {
        waitsOk = false;
        stderr.writeln("autostart: skip " ~ server.qualifiedName ~ " (wait-for failed: " ~
            (wait.refName.length ? wait.refName : wait.url.length ? wait.url : wait.tcp) ~ ")");
        break;
      }
    }
    if (!waitsOk) {
      result.skipped ~= server.qualifiedName;
      continue;
    }

    auto code = startServers(container, basHome, [server], defaultPortRange);
    if (code == 0 && waitForInstancePort(basHome, server.qualifiedName)) {
      result.started ~= server.qualifiedName;
      writeln("autostart: started " ~ server.qualifiedName);
    } else {
      result.failed ~= server.qualifiedName;
      result.ok = false;
      stderr.writeln("autostart: failed " ~ server.qualifiedName);
    }
  }
  return result;
}

/** `basctl autostart`：只打印计划/执行本机 auto-start 节点。 */
int runAutostart(string configFile, string[] rest) {
  bool dryRun;
  foreach (arg; rest) {
    if (arg == "--dry-run")
      dryRun = true;
    else {
      stderr.writeln("Unknown option: " ~ arg);
      return 1;
    }
  }
  if (!exists(configFile)) {
    stderr.writeln("Cannot find config file " ~ configFile);
    return 1;
  }
  try {
    auto container = parseServerXmlFile(configFile);
    auto result = autoStart(container, dirName(dirName(absolutePath(configFile))), dryRun);
    return result.ok ? 0 : 1;
  } catch (Exception e) {
    stderr.writeln("basctl autostart: " ~ e.msg);
    return 1;
  }
}

/**
 * `basctl stop [server.xml] <farm|server|all> [--force] [--timeout=<sec>]`：按运行信息里的 pid
 * 停止实例。
 *
 * pid 取自 `servers/<name>/server.info`，不再委托 `jstart stop`。默认 SIGTERM 并等 `--timeout`
 * 秒（缺省 15），进程不退时报错退出，加 `--force` 直接 SIGKILL（同时跳过身份核对）。停止后删除
 * 运行信息。
 */
int runStop(string configFile, string[] rest) {
  string pattern;
  bool force;
  auto timeoutSec = defaultStopTimeoutSec;
  foreach (arg; rest) {
    if (arg == "--force")
      force = true;
    else if (arg.startsWith("--timeout=")) {
      try
        timeoutSec = parseTimeout(arg["--timeout=".length .. $]);
      catch (Exception e) {
        stderr.writeln(e.msg);
        return 1;
      }
    } else if (arg.startsWith("-")) {
      stopUsage();
      return 1;
    } else if (!pattern.length)
      pattern = arg;
    else {
      stopUsage();
      return 1;
    }
  }
  if (!pattern.length) {
    stopUsage();
    return 1;
  }
  if (!exists(configFile)) {
    stderr.writeln("Cannot find config file " ~ configFile);
    return 1;
  }
  auto container = parseServerXmlFile(configFile);
  auto basHome = dirName(dirName(absolutePath(configFile)));
  auto servers = localServers(container, pattern);
  if (!servers.length) {
    stderr.writeln("No local server matches " ~ pattern);
    return 1;
  }

  int stopped, skipped;
  foreach (server; servers) {
    final switch (stopInstance(basHome, server, force, timeoutSec)) {
    case StopOutcome.stopped: stopped++; break;
    case StopOutcome.notRunning:
    case StopOutcome.failed: skipped++; break;
    }
  }
  writeln(stopped, " servers stopped.",
      skipped ? format!"(%s skipped)"(skipped) : "");
  return skipped ? 1 : 0;
}

/** `stop` 的用法。 */
private void stopUsage() {
  stderr.writeln("Usage: basctl stop [server.xml] <farm|server|all> [--force] [--timeout=<sec>]");
  stderr.writeln("  SIGTERMs the pid recorded in servers/<name>/server.info and waits "
      ~ defaultStopTimeoutSec.to!string
      ~ "s by default; --force SIGKILLs at once.");
  stderr.writeln("  with BAS_PRINCIPAL/BAS_TOKEN the host/instance snapshot is pushed once (best effort).");
}

/** 单个实例的停止结果。 */
private enum StopOutcome {
  /** 已发出信号并确认退出。 */
  stopped,
  /** 本来就没在跑（陈旧信息顺手清掉）。 */
  notRunning,
  /** 停不掉：进程不退、身份不符或发不出信号。 */
  failed,
}

/**
 * 停一个实例：先看运行信息，已经不在就直接清掉陈旧信息（重复 `stop` 不会越做越乱）。
 *
 * 默认先核对身份（{@link bas.serverstatus.pidLooksLikeInstance}）再发 SIGTERM——pid 会被系统
 * 回收，照着一个陈旧 pid 发信号可能伤及无辜。`--force` 跳过核对直接 SIGKILL，留作逃生门。
 */
private StopOutcome stopInstance(string basHome, Server server, bool force, int timeoutSec) {
  auto name = server.qualifiedName;
  auto pid = instancePid(basHome, name);
  auto serverHome = buildPath(basHome, "servers", name);
  if (pid.isNull) {
    // 运行信息可能丢过，但进程还在（例如上一次启动在绑定端口前就写坏了 info）：
    // 按命令行里的 `-Dbas.server` + `-Dbas.home` 找回本实例，先停掉再让 restart 起新的。
    auto stale = instanceProcessIds(name, serverHome);
    if (stale.length == 0) {
      stderr.writeln(name ~ ": no run info (servers/" ~ name ~ "/server.info); "
          ~ "nothing basctl started is running.");
      return StopOutcome.notRunning;
    }
    return stopStaleProcesses(basHome, name, stale, force, timeoutSec);
  }
  if (!processRunning(pid.get)) {
    // 记录的 pid 已经没了，但同实例的进程可能还在（pid 被覆盖/手工 kill 错）：
    // 先按命令行把它停掉，而不是只删 info 留一个端口占用者。
    auto stale = instanceProcessIds(name, serverHome);
    if (stale.length > 0)
      return stopStaleProcesses(basHome, name, stale, force, timeoutSec);
    removeRunInfo(basHome, name);
    writeln(name ~ ": not running; removed stale run info (pid=" ~ pid.get.to!string ~ ").");
    return StopOutcome.notRunning;
  }
  if (!force && !pidLooksLikeInstance(pid.get, name)) {
    stderr.writeln(name ~ ": pid " ~ pid.get.to!string ~ " does not look like this instance "
        ~ "(no -Dbas.server=" ~ name ~ " in its command line); leaving it alone. "
        ~ "Use --force to kill it anyway.");
    return StopOutcome.failed;
  }
  if (force) {
    if (!signalProcess(pid.get, true)) {
      stderr.writeln(name ~ ": cannot SIGKILL pid " ~ pid.get.to!string ~ ".");
      return StopOutcome.failed;
    }
    Thread.sleep(msecs(500));
    if (processRunning(pid.get)) {
      stderr.writeln(name ~ ": pid " ~ pid.get.to!string ~ " is still alive after SIGKILL.");
      return StopOutcome.failed;
    }
  } else {
    if (!signalProcess(pid.get, false)) {
      stderr.writeln(name ~ ": cannot SIGTERM pid " ~ pid.get.to!string ~ ".");
      return StopOutcome.failed;
    }
    if (!waitForExit(pid.get, timeoutSec)) {
      stderr.writeln(name ~ ": pid " ~ pid.get.to!string ~ " did not exit in "
          ~ timeoutSec.to!string ~ "s; rerun with --force to SIGKILL it.");
      return StopOutcome.failed;
    }
  }
  removeRunInfo(basHome, name);
  writeln(name ~ ": stopped (pid=" ~ pid.get.to!string ~ ").");
  return StopOutcome.stopped;
}

/** 停掉按命令行找回的本实例残留进程；全部退出后清掉运行信息。 */
private StopOutcome stopStaleProcesses(string basHome, string name, const(int)[] stale,
    bool force, int timeoutSec) {
  writeln(name ~ ": stopping stale process(es) " ~ stale.map!(p => p.to!string).join(", "));
  foreach (p; stale)
    if (processRunning(p))
      signalProcess(p, force);
  bool failed;
  foreach (p; stale) {
    if (!waitForExit(p, timeoutSec)) {
      stderr.writeln(name ~ ": stale pid " ~ p.to!string ~ " did not exit in "
          ~ timeoutSec.to!string ~ "s; rerun with --force to SIGKILL it.");
      failed = true;
    }
  }
  if (failed)
    return StopOutcome.failed;
  removeRunInfo(basHome, name);
  writeln(name ~ ": stopped stale instance process(es).");
  return StopOutcome.stopped;
}

/** 控制通道 `service:*` 的结果，字段与 `docs/channel-protocol.md` 的应答一致。 */
struct ServiceResult {
  bool ok;
  string state;
  int pid;
  string error;
  string detail;
  string[] logTail;
  bool truncated;
}

/**
 * 执行控制通道的 `service:start|stop|restart`。
 *
 * 实例名来自控制台，只接受 `server.xml` 里本机声明的 `farm.server`；动作走固定的三个分支，
 * 不拼命令行、不把实例名交给 shell。`restart` 先停止，再删除实例目录并重新准备/启动；
 * 动态端口每次都重新分配。
 */
ServiceResult serviceAction(string configFile, string action, string instance) {
  if (action != "start" && action != "stop" && action != "restart")
    return ServiceResult(false, "", 0, "bad-request");
  if (!plainName(instance))
    return ServiceResult(false, "", 0, "bad-request");
  if (!exists(configFile))
    return ServiceResult(false, "", 0, "no-config");

  Container container;
  try {
    container = parseServerXmlFile(configFile);
  } catch (Exception e) {
    return ServiceResult(false, "", 0, "bad-config: " ~ e.msg);
  }
  auto basHome = dirName(dirName(absolutePath(configFile)));

  Server target;
  foreach (server; localServers(container, instance))
    if (server.qualifiedName == instance)
      target = server;
  if (target is null)
    return ServiceResult(false, "", 0, "no-instance");
  applyEngineDefaults(container, [target]);

  if (action == "stop" || action == "restart") {
    final switch (stopInstance(basHome, target, false, defaultStopTimeoutSec)) {
    case StopOutcome.failed: {
      auto result = ServiceResult(false, "", 0, "stop-failed");
      attachFailureDetail(basHome, instance, result);
      return result;
    }
    case StopOutcome.stopped:
    case StopOutcome.notRunning:
      break;
    }
    if (action == "stop")
      return ServiceResult(true, "stopped", 0, "");
  }

  // start/restart 都由 startServers 删除旧实例目录后重建；restart 此时已经停止成功。
  if (startServers(container, basHome, [target], defaultPortRange) != 0) {
    auto result = ServiceResult(false, "", 0, "start-failed");
    attachFailureDetail(basHome, instance, result);
    return result;
  }
  // start 可能因实例已在运行而跳过；此时以 server.info 里的 live pid 为准。
  auto info = readInstanceInfo(basHome, instance);
  auto pid = liveInstancePid(basHome, instance);
  if (info.isNull || pid.isNull) {
    auto result = ServiceResult(false, "", 0, "start-failed");
    attachFailureDetail(basHome, instance, result);
    return result;
  }
  return ServiceResult(true, "running", pid.get, "");
}

/**
 * 给失败结果补上本机可读的详情：准备错误文件与实例 console.out 的尾部。
 *
 * `error` 保持稳定的机器码（`start-failed` 等），人类可读内容只放 `detail` / `logTail`，
 * 两者都限长；完整日志仍由控制台的 `log:read` 按需拉取。
 */
private void attachFailureDetail(string basHome, string instance, ref ServiceResult result) {
  auto errorFile = buildPath(basHome, "servers", instance, "error");
  if (exists(errorFile)) {
    try
      result.detail = truncateUtf8(strip(readText(errorFile)), maxServiceDetailBytes, result.truncated);
    catch (Exception)
      result.detail = "";
  }

  auto logPath = consoleLog(basHome, instance);
  if (!exists(logPath))
    return;
  try {
    auto window = readTail(logPath, maxServiceLogLines);
    if (window.total > maxServiceLogLines)
      result.truncated = true;
    foreach (line; window.lines) {
      bool lineTruncated;
      result.logTail ~= truncateUtf8(line, maxServiceLogLineBytes, lineTruncated);
      result.truncated = result.truncated || lineTruncated;
    }
  } catch (Exception) {
    result.logTail = [];
  }
}

/** 按字节截断 UTF-8 文本，避免切在多字节字符中间。 */
private string truncateUtf8(string text, size_t limit, ref bool truncated) {
  if (text.length <= limit)
    return text;
  auto cut = limit;
  while (cut > 0 && (cast(ubyte) text[cut] & 0xC0) == 0x80)
    cut--;
  truncated = true;
  return text[0 .. cut];
}

/** 等进程退出，最多 `timeoutSec` 秒；已经退出返回 true。 */
private bool waitForExit(int pid, int timeoutSec) {
  auto waited = 0;
  while (processRunning(pid) && waited < timeoutSec * 1000) {
    Thread.sleep(msecs(100));
    waited += 100;
  }
  return !processRunning(pid);
}

/** 删除实例的运行信息 `servers/<name>/server.info`。 */
private void removeRunInfo(string basHome, string name) {
  removeInstanceInfo(basHome, name);
}

/** 解析 `--timeout=<sec>`，非法或负数即抛异常。 */
private int parseTimeout(string text) {
  int seconds;
  try
    seconds = strip(text).to!int;
  catch (Exception)
    throw new Exception("Invalid timeout: " ~ text);
  if (seconds < 0)
    throw new Exception("Invalid timeout: " ~ text);
  return seconds;
}

/** 选择部署在本机、且匹配 pattern（`all` / farm 名 / `farm.server`）的 server。 */
Server[] localServers(Container container, string pattern) {
  auto ips = localAddresses();
  Server[] servers;
  foreach (farm; container.farms) {
    foreach (server; farm.servers) {
      if (!ips.canFind(server.host.ip))
        continue;
      if (pattern == "all" || pattern == farm.name || pattern == server.qualifiedName)
        servers ~= server;
    }
  }
  return servers;
}

/** 一个已备好 spec 的实例。 */
private struct PreparedServer {
  Server server;
  string spec;
  /** 启动前写下的运行信息（无 pid），确认存活后补上 pid 整文件重写。 */
  ServerInfo info;
}

/**
 * 启动前写第一段运行信息（不含 pid），兼作端口预留：动态端口在这里定下并回填 `server.http`，
 * 随后生成 spec 就能带上 `--port=`（与静态端口同一条参数）。
 *
 * 失败（区间没有空闲端口、拿不到端口锁）返回空，调用方跳过这个实例。
 */
private Nullable!ServerInfo reserveInstance(string basHome, Container container, Server server,
    PortRange range, string startedAt) {
  auto name = server.qualifiedName;
  auto info = describeInstance(container, server, startedAt);
  if (server.http > 0) {
    // 固定端口先确认没人监听：Tomcat 的 connector 初始化失败只记日志、不会让进程退出，
    // 直接起会留下「进程活着但没有监听端口」的假实例，所以要在拉起前挡住。
    if (!canBindPort("", cast(ushort) server.http)) {
      auto message = name ~ ": port " ~ server.http.to!string ~ " is already in use";
      auto pids = instanceProcessIds(name, buildPath(basHome, "servers", name));
      if (pids.length > 0)
        message ~= "; stale instance process(es): " ~ pids.map!(p => p.to!string).join(", ");
      auto listeners = listeningProcessIds(cast(ushort) server.http);
      if (listeners.length > 0)
        message ~= "; listening pid(s): " ~ listeners.map!(p => p.to!string).join(", ");
      message ~= ". Stop the process holding the port and retry.";
      stderr.writeln(message);
      mkdirRecurse(buildPath(basHome, "servers", name));
      write(buildPath(basHome, "servers", name, "error"), message ~ "\n");
      return Nullable!ServerInfo.init;
    }
    writeInstanceInfo(basHome, name, info);
    return nullable(info);
  }

  // start/restart 已删除实例目录，动态端口每次重新分配。
  auto reservation = reservePort(basHome, name, range, 0,
      (port) {
        auto reserved = info;
        reserved.httpPort = port;
        writeInstanceInfo(basHome, name, reserved);
      });
  if (reservation.port.isNull) {
    stderr.writeln(name ~ ": cannot allocate a port, " ~ reservation.reason);
    return Nullable!ServerInfo.init;
  }
  info.httpPort = reservation.port.get;
  // 回填到 server：spec 的 `--port=` 由 `appArgsFor(server)` 拼出，读的就是这个字段；不回填的
  // 话动态端口只写进了运行信息，应用却还在用引擎的缺省端口（路由会指到一个没人听的端口）。
  server.http = info.httpPort;
  writeln(format!"%s: port %s (range %s)"(name, info.httpPort, range));
  return nullable(info);
}

/**
 * 由配置推导实例运行信息：id / engine（`<type>-<version>`）/ http 端口 / 各 webapp 及其对外 url。
 *
 * webapp 段的 id 与 launch spec 的 `[subapp <id>]` 同源（都由 context path 推导），运行信息与
 * spec 因此能按 id 对上号；`url` 未声明时读者回退 `context`，与路由渲染的规则一致。
 */
ServerInfo describeInstance(Container container, Server server, string startedAt) {
  ServerInfo info;
  info.id = server.qualifiedName;
  info.engine = engineRefText(server.farm.engine);
  info.httpPort = server.http > 0 ? cast(ushort) server.http : 0;
  info.host = server.host is null ? "" : server.host.ip;
  info.started = startedAt;
  string[] used;
  foreach (app; container.getWebapps(server)) {
    auto id = subappId(app.contextPath, used);
    used ~= id;
    info.webapps ~= WebappInfo(id, app.uri, app.contextPath.length ? app.contextPath : "/",
        app.urls.dup, app.routeGroups(container));
  }
  return info;
}

/**
 * 为单个 `<server>` 生成 spec：解析 webapp、确保引擎依赖本地齐备、写出 `[engine] init` 命令行
 * 与 `servers/<name>/launch.jstart`。成功返回 spec 路径，失败返回空。
 */
private Nullable!string prepareServer(string basHome, Container container, Server server) {
  auto webapps = container.getWebapps(server);
  if (!webapps.length) {
    writeln(server.qualifiedName ~ ": no webapp deployed, skipped.");
    return Nullable!string.init;
  }

  auto engine = server.farm.engine;
  string containerType;
  try {
    containerType = containerTypeOf(engine);
  } catch (ServerXmlException e) {
    stderr.writeln(server.qualifiedName ~ ": " ~ e.msg);
    return Nullable!string.init;
  }
  if (containerType == containerTypeNative)
    return prepareNative(basHome, container, server, webapps);

  bool standalone = containerType != containerTypeTomcatServer;
  auto standaloneError = standaloneWebappError(containerType, engine.name, webapps.length);
  if (standaloneError.length) {
    stderr.writeln(server.qualifiedName ~ ": " ~ standaloneError);
    return Nullable!string.init;
  }

  auto serverDir = buildPath(basHome, "servers", server.qualifiedName);
  mkdirPrivate(serverDir);
  auto errorFile = buildPath(serverDir, "error");
  if (exists(errorFile))
    remove(errorFile);
  auto missings = resolveWebapps(basHome, container.repository, container.snapshotRepo, webapps);
  if (missings.length) {
    write(errorFile, missings.join("\n"));
    stderr.writeln("Cannot resolve " ~ server.qualifiedName ~ ", see details: " ~ errorFile);
    return Nullable!string.init;
  }

  string[] engineDeps;
  if (!collectEngineDeps(container, engine, containerType, container.repository, container.snapshotRepo,
      engineDeps))
    return Nullable!string.init;

  auto appArgs = appArgsFor(server);
  string entry;
  const(SubappSpec)[] subapps;
  if (standalone) {
    entry = webapps[0].docBase;
    if (webapps[0].contextPath.length)
      appArgs ~= "--path=" ~ webapps[0].contextPath;
  } else {
    subapps = subappSpecs(webapps);
  }

  auto initCommand = engineInitCommand(containerType, engine.version_);
  auto spec = instanceLaunchSpec(basHome, server.qualifiedName);
  mkdirRecurse(dirName(spec));
  write(spec, renderLaunchSpec(buildPath(basHome, "servers"), server.qualifiedName, basHome,
      initCommand, engineDeps, runtimeArgsFor(server), appArgs, subapps, entry));
  auto legacySpec = buildPath(basHome, "conf", server.qualifiedName ~ ".jstart");
  if (exists(legacySpec))
    remove(legacySpec);
  writeln(server.qualifiedName ~ ": wrote " ~ spec);
  if (!resolveSpec(spec, repoArgsFor(container, server)))
    return Nullable!string.init;
  return nullable(spec);
}

/** native engine 的 spec：取 tar.gz 后由 `basctl make native` 解压并 exec。 */
private Nullable!string prepareNative(string basHome, Container container, Server server, Webapp[] webapps) {
  if (webapps.length != 1) {
    stderr.writeln(server.qualifiedName ~ ": native engine requires exactly one webapp, got "
        ~ webapps.length.to!string);
    return Nullable!string.init;
  }
  auto app = webapps[0];
  auto artifact = toArtifact(app.uri);
  if (artifact.packaging != "tar.gz" && artifact.packaging != "tgz") {
    stderr.writeln(server.qualifiedName ~ ": native engine requires a tar.gz artifact: " ~ app.uri);
    return Nullable!string.init;
  }
  auto serverDir = buildPath(basHome, "servers", server.qualifiedName);
  mkdirPrivate(serverDir);
  auto errorFile = buildPath(serverDir, "error");
  if (exists(errorFile))
    remove(errorFile);
  auto spec = instanceLaunchSpec(basHome, server.qualifiedName);
  mkdirRecurse(dirName(spec));
  string[] args;
  if (server.http > 0)
    args ~= "--port=" ~ server.http.to!string;
  args ~= "--path=" ~ (app.contextPath.length ? app.contextPath : "/");
  // native 没有 JVM 启动器，进程身份和 -D 参数要直接交给可执行文件。
  args ~= "-Dbas.server=" ~ server.qualifiedName;
  args ~= "-Dbas.home=" ~ basHome;
  if (!server.farm.serverOptions.isNull)
    foreach (opt; splitServerOptions(server.farm.serverOptions.get))
      if (opt.startsWith("-D"))
        args ~= opt;
  auto initCommand = basctlExecutable() ~ " make native --name=" ~ shellQuote(artifact.artifactId);
  if (!app.exec.isNull && app.exec.get.length)
    initCommand ~= " --exec=" ~ shellQuote(app.exec.get);
  write(spec, renderLaunchSpec(buildPath(basHome, "servers"), server.qualifiedName, basHome,
      initCommand, [], [], args, null, app.uri));
  writeln(server.qualifiedName ~ ": wrote " ~ spec);
  if (!resolveSpec(spec, repoArgsFor(container, server)))
    return Nullable!string.init;
  return nullable(spec);
}

/** 实例 launch spec 的存放路径：`<basHome>/servers/<instance>/launch.jstart`。 */
string instanceLaunchSpec(string basHome, string instance) {
  return buildPath(basHome, "servers", instance, launchSpecFile);
}

/**
 * 嵌入式引擎（`tomcat` / `undertow` / `jetty`）只运行一个 webapp；部署多个时返回给运维看的错误信息，合法时返回空串。
 */
string standaloneWebappError(string containerType, string engineName, size_t webappCount) {
  if (containerType != containerTypeTomcatServer && webappCount > 1)
    return "engine " ~ engineName ~ " type=\"" ~ containerType ~ "\" runs a single webapp, but "
      ~ webappCount.to!string ~ " are deployed; use type=\"" ~ containerTypeTomcatServer ~ "\"";
  return "";
}

/** 把 server 的 webapp 列表转成 spec 的 `[subapp]` 段（id 由 context path 推导并去重）。 */
SubappSpec[] subappSpecs(Webapp[] webapps) {
  SubappSpec[] specs;
  string[] used;
  foreach (app; webapps) {
    auto id = subappId(app.contextPath, used);
    used ~= id;
    auto libs = app.libs.isNull ? "" : strip(app.libs.get);
    specs ~= SubappSpec(id, app.docBase, app.contextPath, libs);
  }
  return specs;
}

/** subapp 段头 id：由 context path 推导（非 `[A-Za-z0-9._-]` 换成 `-`），必要时加序号。 */
string subappId(string contextPath, const(string)[] used) {
  string id;
  foreach (c; strip(contextPath)) {
    if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')
        || c == '.' || c == '_' || c == '-')
      id ~= c;
    else
      id ~= '-';
  }
  while (id.length && id[0] == '-')
    id = id[1 .. $];
  while (id.length && id[$ - 1] == '-')
    id = id[0 .. $ - 1];
  if (id.length == 0)
    id = "ROOT";
  auto base = id;
  for (int n = 2; used.canFind(id); n++)
    id = base ~ "-" ~ n.to!string;
  return id;
}

/**
 * 拆 `<server-options>`：按空白分词，支持单/双引号；反斜杠原样保留（兼容 Windows 路径）。
 *
 * `<server-options>-Dems.profile=x -Duser.timezone=Asia/Shanghai</server-options>` 这种一行多个
 * 参数是常见写法；整行当成一个 JVM 参数会让前一个 `-D` 的值把后面的选项一起吞掉。
 */
private string[] splitServerOptions(string text) {
  string[] args;
  string current;
  bool started, inSingle, inDouble;
  foreach (c; text) {
    if (c == '\'' && !inDouble) {
      inSingle = !inSingle;
      started = true;
      continue;
    }
    if (c == '"' && !inSingle) {
      inDouble = !inDouble;
      started = true;
      continue;
    }
    if (!inSingle && !inDouble
        && (c == ' ' || c == '\t' || c == '\r' || c == '\n')) {
      if (started) {
        args ~= current;
        current = "";
        started = false;
      }
      continue;
    }
    current ~= c;
    started = true;
  }
  if (started)
    args ~= current;
  return args;
}

/** `[runtime]`：bas 的 JVM 默认参数 + `<farm><server-options>`。 */
string[] runtimeArgsFor(Server server) {
  auto farm = server.farm;
  auto heap = server.maxHeapSize.length ? server.maxHeapSize : "300M";
  string[] args = ["-server", "-Djava.awt.headless=true", "-Xmx" ~ heap,
    "-Djava.security.egd=file:/dev/./urandom", "-Dbas.server=" ~ server.qualifiedName];
  if (!farm.serverOptions.isNull)
    args ~= splitServerOptions(farm.serverOptions.get);
  return args;
}

/** `[args]`：透传给容器入口的参数（端口、JSP 开关与 `<http>` 连接器参数）。 */
string[] appArgsFor(Server server) {
  string[] args;
  if (server.http > 0)
    args ~= "--port=" ~ server.http.to!string;
  // JSP 只对 tomcat-server（全量发行包）有意义：嵌入式引擎固定屏蔽 Jasper SCI
  if (server.farm.engine.jspSupport && server.farm.engine.typ == containerTypeTomcatServer)
    args ~= "--jsp=true";
  args ~= connectorArgs(server.farm.http);
  return args;
}

/**
 * `<http>` 连接器参数 → 引擎属性（`--Dconnector.*`）。嵌入式引擎直接消费；
 * `tomcat-server` 由 creator 渲染进 `conf/server.xml` 的 `<Connector>`。
 * `accept-count` / `max-connections` 只覆盖显式给出的项，其余取 basctl 的缺省值。
 */
private string[] connectorArgs(HttpConnector http) {
  string[] args = [
    "--Dconnector.enableLookups=" ~ (http.enableLookups ? "true" : "false"),
    "--Dconnector.disableUploadTimeout=" ~ (http.disableUploadTimeout ? "true" : "false"),
    "--Dconnector.connectionTimeout=" ~ http.connectionTimeout.to!string
  ];
  if (!http.acceptCount.isNull)
    args ~= "--Dconnector.acceptCount=" ~ http.acceptCount.get.to!string;
  if (!http.maxConnections.isNull)
    args ~= "--Dconnector.maxConnections=" ~ http.maxConnections.get.to!string;
  return args;
}

/**
 * `[engine]` 依赖行：`engines.ini` 中该容器类型的默认集（展开 `{version}` / `{bas}`）
 * 与 `<engine><jar>` 合并的结果——GA 相同覆盖，其余追加（见 {@link resolveEngineDeps}）。
 *
 * 逐条校验确保本地齐备（gav 走 jstart fetch），缺失即失败——避免 `run` 阶段才发现。
 */
bool collectEngineDeps(Container container, Engine engine, string containerType, Repository repo,
    SnapshotRepo snapshotRepo, ref string[] deps) {
  deps ~= resolveEngineDeps(container, engine, containerType);
  foreach (dep; deps) {
    if (!isMavenCoord(dep))
      continue;
    auto artifact = parseArtifact(dep);
    if (resolveArtifact(repo, snapshotRepo, artifact).isNull) {
      stderr.writeln("Cannot resolve engine dependency " ~ dep);
      return false;
    }
  }
  return true;
}

/** 把 argv 拼成一条 shell 命令（每个参数单独加引号）。 */
private string shellJoin(const(string)[] args) {
  string[] quoted;
  foreach (arg; args)
    quoted ~= shellQuote(arg);
  return quoted.join(" ");
}

/**
 * 调用 jstart（`resolve` / `run`）时的仓库参数：本地库取 `<repository local>`，
 * 缺省退回 `<snapshot-repo local>`；上游分别是 `<repository remote>` 与
 * `<snapshot-repo remote>`（快照仓库走独立的 `--snapshot-remote=`），token 合并为
 * `[token@]url` 随地址一起传递。
 * 都没配时不传，交给 jstart 的内置默认。
 */
string[] repoArgs(Container container) {
  string[] args;
  auto local = container.repository.local;
  if ((local.isNull || !strip(local.get).length) && !container.snapshotRepo.local.isNull)
    local = container.snapshotRepo.local;
  if (!local.isNull && strip(local.get).length)
    args ~= "--local=" ~ strip(local.get);
  if (container.repository.repoSpecs.length)
    args ~= "--remote=" ~ container.repository.repoSpecs.join(",");
  if (container.snapshotRepo.repoSpecs.length)
    args ~= "--snapshot-remote=" ~ container.snapshotRepo.repoSpecs.join(",");
  return args;
}

/** native target 的 jstart 参数：--remote 指向 /native，不再传 snapshot-remote。 */
private string[] nativeRepoArgs(Container container) {
  string[] args;
  auto local = container.repository.local;
  if ((local.isNull || !strip(local.get).length) && !container.nativeRepo.local.isNull)
    local = container.nativeRepo.local;
  if (!local.isNull && strip(local.get).length)
    args ~= "--local=" ~ strip(local.get);
  if (container.nativeRepo.repoSpecs.length)
    args ~= "--remote=" ~ container.nativeRepo.repoSpecs.join(",");
  return args;
}

private string[] repoArgsFor(Container container, Server server) {
  return server.farm.engine.typ == containerTypeNative
      ? nativeRepoArgs(container) : repoArgs(container);
}

/** `jstart [repo] resolve <spec>`：校验 spec 与各 webapp 的依赖是否齐备。 */
private bool resolveSpec(string spec, const(string)[] repos) {
  auto started = MonoTime.currTime;
  auto res = execute([jstartCommand()] ~ repos ~ ["resolve", spec], null, Config.stderrPassThrough);
  auto resolveMs = elapsedMs(started);
  if (resolveMs >= slowPhaseMs)
    writeln(format!"[timing] jstart resolve: %dms"(resolveMs));
  if (res.status != 0) {
    stderr.writeln("jstart resolve " ~ spec ~ " failed with exit code " ~ res.status.to!string);
    return false;
  }
  return true;
}

/** 后台启动：`nohup jstart run <spec>` 并把控制台输出写进日志，返回进程 pid（0 表示失败）。 */
private int launchBackground(string spec, string log, const(string)[] repos) {
  mkdirRecurse(dirName(log));
  auto cmd = "nohup " ~ shellJoin([jstartCommand()] ~ repos ~ ["run", spec])
    ~ " >> " ~ shellQuote(log) ~ " 2>&1 < /dev/null & echo $!";
  auto res = execute(["/bin/sh", "-c", cmd]);
  if (res.status != 0)
    return 0;
  auto text = strip(res.output);
  try
    return text.to!int;
  catch (Exception)
    return 0;
}

/** 启动前准备日志：`servers/<name>/logs` → `logs/<name>`，并归档旧 console.out。 */
private void prepareLog(string basHome, Server server) {
  auto logDir = buildPath(basHome, "logs", server.qualifiedName);
  mkdirRecurse(logDir);
  linkIfMissing(logDir, buildPath(basHome, "servers", server.qualifiedName, "logs"));
  rollLog(basHome, server);
}

/**
 * 打印日志末尾若干行，方便一眼看出启动失败原因（读法与 `basctl logs` 同一条，
 * 见 {@link bas.logs.readTail}）。
 */
private void printLogTail(string log) {
  foreach (line; readTail(log, 20).lines)
    stderr.writeln("  | " ~ line);
}
