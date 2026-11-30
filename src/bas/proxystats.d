/* Copyright (C) 2026 Beangle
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
 * 读取 HAProxy stats socket，生成 `report:health.proxy`。
 *
 * 只读：只发 `show stat` / `show servers state`，不执行任何会改变代理状态的命令。
 * socket 由 bashub 生成的 `haproxy.cfg` 里的 `stats socket` 提供，固定路径见
 * {@link proxyStatsSocket}。
 * 取不到就报 `available:false`，不伪造后端状态。
 */
module bas.proxystats;

import core.time : seconds;
import std.algorithm : sort;
import std.array : appender, split;
import std.conv : to;
import std.file : exists;
import std.json : JSONType, JSONValue;
import std.path : buildPath;
import std.socket : AddressFamily, Socket, SocketOption, SocketOptionLevel, SocketType, UnixAddress;
import std.string : indexOf, strip;

/// 生成的 haproxy.cfg 中 `stats socket` 的固定路径。
enum proxyStatsSocket = "/run/haproxy-bas.sock";

/// 单个 backend server 的健康字段；输出前按 backend、name 排序。
private struct ProxyServer {
  string backend;
  string name;
  string addr;
  string status;
  string checkStatus;
  long lastChange;
}

/**
 * `report:health.proxy`：
 *
 * - 本机没有应用过代理（`$BAS_HOME/proxy/haproxy.applied` 不存在）→ `null`，报文里不带这个字段；
 * - 应用过但 socket 不在/读不到 → `{available:false}`；
 * - 读到 → `{available:true, servers:[...]}`。
 *
 * `haproxy.applied` 是空文件，只表示“本机成功应用过代理”，不携带 endpoint 名；
 * 健康数据按节点统计，不做域名维度。
 */
JSONValue proxyHealthReport(string basHome) {
  auto appliedFile = buildPath(basHome, "proxy", "haproxy.applied");
  if (!exists(appliedFile))
    return JSONValue(null);

  JSONValue body = ["available": JSONValue(false)];
  if (!exists(proxyStatsSocket))
    return body;
  try {
    auto text = queryStats(proxyStatsSocket);
    if (text.indexOf("pxname") < 0)
      return body;
    // HAProxy 3.4 的 show stat 可能把 server 的 addr 留空；show servers state
    // 里有 srv_addr/srv_port，用它补地址，状态仍以 show stat 为准。
    string stateText;
    try
      stateText = queryStats(proxyStatsSocket, "show servers state\n");
    catch (Exception) {
      // 旧版本或权限不足时退回 show stat 的 addr。
    }
    body = proxyHealthFromStats(text, stateText);
  } catch (Exception) {
    // socket 存在但连不上/读不到：保持 available:false，不把失败伪装成“没有后端”。
  }
  return body;
}

/// 把 `show stat` 的 CSV 转成 `proxy` 对象；单独暴露出来便于测试。
/// `serverState` 是 `show servers state` 的原文，可用来补空的 `addr`。
JSONValue proxyHealthFromStats(string text, string serverState = "") {
  bool truncated;
  auto servers = parseServers(text, truncated);
  if (serverState.length > 0)
    fillMissingAddresses(servers, serverState);
  JSONValue body = [
    "available": JSONValue(true),
    "servers": JSONValue(servers)
  ];
  if (truncated)
    body["truncated"] = JSONValue(true);
  return body;
}

/// 用 `show servers state` 的 srv_addr/srv_port 补 `show stat` 里空的地址。
private void fillMissingAddresses(ref JSONValue[] servers, string text) {
  string[] header;
  string[string] addresses;
  foreach (lineText; text.split('\n')) {
    auto trimmed = lineText.strip;
    if (trimmed.length == 0)
      continue;
    if (trimmed.length > 0 && trimmed[0] == '#') {
      if (header.length == 0)
        header = trimmed[1 .. $].strip.split;
      continue;
    }
    if (header.length == 0)
      continue;
    auto row = trimmed.split;
    auto beName = columnOf(header, "be_name");
    auto srvName = columnOf(header, "srv_name");
    auto addr = columnOf(header, "srv_addr");
    auto port = columnOf(header, "srv_port");
    if (beName < 0 || srvName < 0 || addr < 0)
      continue;
    auto backend = valueOf(row, beName);
    auto name = valueOf(row, srvName);
    auto host = valueOf(row, addr);
    if (backend.length == 0 || name.length == 0 || host.length == 0 || host == "-")
      continue;
    auto textPort = valueOf(row, port);
    auto address = host.indexOf(":") >= 0 && !(host.length > 0 && host[0] == '[') ? "[" ~ host ~ "]" : host;
    if (textPort.length > 0 && textPort != "-" && textPort != "0")
      address ~= ":" ~ textPort;
    addresses[backend ~ "\0" ~ name] = address;
  }
  foreach (ref server; servers) {
    auto backend = server["backend"].type == JSONType.string ? server["backend"].str : "";
    auto name = server["name"].type == JSONType.string ? server["name"].str : "";
    auto current = server["addr"].type == JSONType.string ? server["addr"].str : "";
    if (current.length > 0)
      continue;
    if (auto found = (backend ~ "\0" ~ name) in addresses)
      server["addr"] = JSONValue(*found);
  }
}

private string queryStats(string path, string command = "show stat\n") {
  auto socket = new Socket(AddressFamily.UNIX, SocketType.STREAM);
  scope (exit) socket.close();
  socket.setOption(SocketOptionLevel.SOCKET, SocketOption.RCVTIMEO, 2.seconds);
  socket.connect(new UnixAddress(path));
  socket.send(command);

  ubyte[16384] buffer;
  string output;
  while (output.length < 256 * 1024) {
    auto n = socket.receive(buffer);
    if (n == 0)
      break;
    output ~= cast(string) buffer[0 .. n];
  }
  return output;
}

/// 解析 HAProxy 的 CSV；`show stat` 的字段可能带引号，不能直接 split。
private string[][] parseCsv(string text) {
  string[][] rows;
  string[] row;
  string field;
  bool quoted;
  bool escaped;

  foreach (i, ch; text) {
    if (escaped) {
      escaped = false;
      continue;
    }
    if (quoted) {
      if (ch == '"') {
        if (i + 1 < text.length && text[i + 1] == '"') {
          field ~= '"';
          escaped = true;
        } else {
          quoted = false;
        }
      } else {
        field ~= ch;
      }
      continue;
    }
    if (ch == '"') {
      quoted = true;
    } else if (ch == ',') {
      row ~= field;
      field = "";
    } else if (ch == '\n') {
      row ~= field;
      rows ~= row;
      row = null;
      field = "";
    } else if (ch != '\r') {
      field ~= ch;
    }
  }
  if (field.length > 0 || row.length > 0) {
    row ~= field;
    rows ~= row;
  }
  return rows;
}

private JSONValue[] parseServers(string text, out bool truncated) {
  truncated = false;
  auto rows = parseCsv(text);
  if (rows.length < 2)
    return [];

  auto header = rows[0];
  auto px = columnOf(header, "pxname");
  auto sv = columnOf(header, "svname");
  auto addr = columnOf(header, "addr");
  auto status = columnOf(header, "status");
  auto check = columnOf(header, "check_status");
  auto lastchg = columnOf(header, "lastchg");
  auto typ = columnOf(header, "type");
  if (px < 0 || sv < 0 || status < 0)
    return [];

  ProxyServer[] servers;
  foreach (row; rows[1 .. $]) {
    if (typ >= 0 && (typ >= row.length || row[typ] != "2"))
      continue;
    auto backend = valueOf(row, px);
    auto name = valueOf(row, sv);
    if (backend.length == 0 || name.length == 0)
      continue;
    long changed;
    try
      changed = valueOf(row, lastchg).to!long;
    catch (Exception)
      changed = 0;
    servers ~= ProxyServer(backend, name, valueOf(row, addr), valueOf(row, status),
        valueOf(row, check), changed);
  }
  servers.sort!((left, right) => left.backend == right.backend
      ? left.name < right.name : left.backend < right.backend);

  if (servers.length > 200) {
    servers = servers[0 .. 200];
    truncated = true;
  }
  JSONValue[] result;
  foreach (server; servers)
    result ~= JSONValue([
      "backend": JSONValue(server.backend),
      "name": JSONValue(server.name),
      "addr": JSONValue(server.addr),
      "status": JSONValue(server.status),
      "checkStatus": JSONValue(server.checkStatus),
      "lastChangeSeconds": JSONValue(server.lastChange)
    ]);
  return result;
}

private int columnOf(string[] header, string name) {
  foreach (i, value; header)
    if (value == name || value == "# " ~ name)
      return cast(int) i;
  return -1;
}

private string valueOf(string[] row, int index) {
  return index >= 0 && index < cast(int) row.length ? row[index].strip : "";
}
