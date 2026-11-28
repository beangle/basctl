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
 * 只读：只发 `show stat`，不执行任何会改变代理状态的命令。socket 由 bashub 生成的
 * `haproxy.cfg` 里的 `stats socket` 提供，固定路径见 {@link proxyStatsSocket}。
 * 取不到就报 `available:false`，不伪造后端状态。
 */
module bas.proxystats;

import core.time : seconds;
import std.algorithm : sort;
import std.array : appender;
import std.conv : to;
import std.file : exists, readText;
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
 * - 本机没有应用过代理（`$BAS_HOME/proxy/haproxy.endpoint` 不存在）→ `null`，报文里不带这个字段；
 * - 应用过但 socket 不在/读不到 → `{endpoint, available:false}`；
 * - 读到 → `{endpoint, available:true, servers:[...]}`。
 */
JSONValue proxyHealthReport(string basHome) {
  auto endpointFile = buildPath(basHome, "proxy", "haproxy.endpoint");
  if (!exists(endpointFile))
    return JSONValue(null);

  string endpoint;
  try
    endpoint = readText(endpointFile).strip;
  catch (Exception)
    return JSONValue(null);
  if (endpoint.length == 0)
    return JSONValue(null);

  JSONValue body = [
    "endpoint": JSONValue(endpoint),
    "available": JSONValue(false)
  ];
  if (!exists(proxyStatsSocket))
    return body;
  try {
    auto text = queryStats(proxyStatsSocket);
    if (text.indexOf("pxname") < 0)
      return body;
    body = proxyHealthFromStats(endpoint, text);
  } catch (Exception) {
    // socket 存在但连不上/读不到：保持 available:false，不把失败伪装成“没有后端”。
  }
  return body;
}

/// 把 `show stat` 的 CSV 转成 `proxy` 对象；单独暴露出来便于测试。
JSONValue proxyHealthFromStats(string endpoint, string text) {
  bool truncated;
  auto servers = parseServers(text, truncated);
  JSONValue body = [
    "endpoint": JSONValue(endpoint),
    "available": JSONValue(true),
    "servers": JSONValue(servers)
  ];
  if (truncated)
    body["truncated"] = JSONValue(true);
  return body;
}

private string queryStats(string path) {
  auto socket = new Socket(AddressFamily.UNIX, SocketType.STREAM);
  scope (exit) socket.close();
  socket.setOption(SocketOptionLevel.SOCKET, SocketOption.RCVTIMEO, 2.seconds);
  socket.connect(new UnixAddress(path));
  socket.send("show stat\n");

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
