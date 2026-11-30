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

/** Unit tests for the HAProxy stats CSV parser. */
module test.proxystats_test;

import bas.proxystats : proxyHealthFromStats, proxyHealthReport;

import std.file : exists, mkdirRecurse, remove, rmdirRecurse, write;
import std.json : JSONType;
import std.path : buildPath;
import std.uuid : randomUUID;

@("proxyHealthReport reads only the persistent applied marker") unittest {
  auto home = buildPath("/tmp", "basctl-proxy-" ~ randomUUID().toString);
  scope (exit) {
    if (exists(home))
      rmdirRecurse(home);
  }
  auto proxyDir = buildPath(home, "proxy");
  mkdirRecurse(proxyDir);

  write(buildPath(proxyDir, "haproxy.applied"), "");
  auto body = proxyHealthReport(home);
  assert(("endpoint" in body.object) is null);
  assert(body["available"].type == JSONType.true_ || body["available"].type == JSONType.false_);

  // 旧临时请求文件不再作为健康标记。
  remove(buildPath(proxyDir, "haproxy.applied"));
  write(buildPath(proxyDir, "haproxy.endpoint"), "manual");
  body = proxyHealthReport(home);
  assert(body.type == JSONType.null_);
}

@("proxyHealthFromStats keeps only backend server rows and their health fields") unittest {
  auto body = proxyHealthFromStats("# pxname,svname,status,check_status,lastchg,addr,type\n"
      ~ "app,s1,UP,L4OK,3600,10.0.0.1:8080,2\n"
      ~ "app,s2,DOWN,L4CON,120,10.0.0.2:8080,2\n"
      ~ "app,BACKEND,UP,,,10.0.0.1:8080,1\n"
      ~ "micdn,BACKEND,UP,,,10.0.0.31:8888,1\n");

  assert(body["available"].boolean);
  assert(body["servers"].type == JSONType.array);
  auto servers = body["servers"].array;
  assert(servers.length == 2, body.toString);
  assert(servers[0]["backend"].str == "app");
  assert(servers[0]["name"].str == "s1");
  assert(servers[0]["status"].str == "UP");
  assert(servers[0]["checkStatus"].str == "L4OK");
  assert(servers[0]["lastChangeSeconds"].integer == 3600);
  assert(servers[1]["status"].str == "DOWN");
  assert(servers[1]["checkStatus"].str == "L4CON");
  assert(servers[1]["lastChangeSeconds"].integer == 120);
}

@("proxyHealthFromStats fills an empty addr from show servers state") unittest {
  auto body = proxyHealthFromStats(
      "# pxname,svname,status,check_status,lastchg,addr,type\n"
      ~ "bas_platform,127_0_0_1_9980,UP,L4OK,85121,,2\n",
      "1\n# be_id be_name srv_id srv_name srv_addr srv_op_state srv_port\n"
      ~ "1 bas_platform 1 127_0_0_1_9980 127.0.0.1 0 9980\n");
  auto servers = body["servers"].array;
  assert(servers.length == 1);
  assert(servers[0]["addr"].str == "127.0.0.1:9980");
}

@("proxyHealthFromStats parses quoted server names and running check markers") unittest {
  auto body = proxyHealthFromStats("# pxname,svname,status,check_status,lastchg,addr,type\n"
      ~ "app,\"s,1\",UP,\"* L7OK\",10,10.0.0.1:8080,2\n");
  auto servers = body["servers"].array;
  assert(servers.length == 1);
  assert(servers[0]["name"].str == "s,1");
  assert(servers[0]["checkStatus"].str == "* L7OK");
}

@("proxyHealthFromStats returns no servers for an empty or malformed table") unittest {
  auto body = proxyHealthFromStats("# pxname,svname,status\n");
  assert(body["available"].boolean);
  assert(body["servers"].array.length == 0);
}
