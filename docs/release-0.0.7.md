# Release 0.0.7

发布日期：2026-12-05
计划 tag：`v0.0.7`

本版本把 Tomcat 发行包改为按版本共享的只读缓存，实例的 `lib` 不再各自保存一份
Tomcat/引擎 jar；同时补上 basctl init 和 DEB/RPM 的 `engines` 目录。

## 共享 Tomcat 缓存

- 缓存位置：`$BAS_HOME/engines/tomcat-<version>/`。
- 缓存只保留 Tomcat 的 `lib/*.jar` 和 `bin/*.jar`；`conf`、`webapps` 仍按实例生成。
- 实例的 `lib/bin` 是指向缓存的软链，不再复制整套 Tomcat。
- 缓存构建：
  - `engines/.tomcat-<version>.lock` 上 `flock`，同版本只有一个进程构建；
  - 在唯一 `.tmp-*` 目录中解压，写 `.complete`（格式版本 + 源 zip SHA-256）；
  - 完成后原子 `rename`；成品目录和文件只读（`0555/0444`）。
- 进程崩溃留下的 `.tmp-*` 由下一个持锁进程清理；`flock` 在进程退出时由内核释放，
  不会留下永久死锁。
- `engines/.tomcat-<version>.lock` 是零字节的 flock 锚点，会一直保留；它不代表构建未完成，
  也不代表仍被锁定，不要删除（删除会破坏等待者/新进程的互斥）。看到 `.tmp-*` 才是异常残留。
- 缓存保留完整 Tomcat jar；`--jsp=false` 的实例不链接 `jsp-api`、`jasper`、`ecj` 等。

## 引擎/驱动 jar

- 引擎 classpath 中位于本地 Maven 仓库的 release jar，实例 `lib` 直接软链；
- SNAPSHOT、临时路径和本地构建 jar 仍然复制，避免后续发布改到已启动实例的依赖。
- 驱动 jar 需要本地 Maven 仓库长期保留对应版本；清理仓库会让软链失效。

## 版本与目录

- `basctl` 生成 `[engine] init` 时带上 `--version=<engine version>`，`make` 用它定位
  `engines/tomcat-<version>`。
- `basctl init` 创建 `engines` 父目录（`0750`）；DEB `postinst`、RPM `%post` 同样创建并
  授权给 `bas:beangle`。具体版本目录由首次 `make` 懒创建。

## 升级

1. 安装 basctl/basagent 0.0.7；
2. 已有实例在下次 `basctl start` 时会重建 `servers/<name>`，自动改为软链到新缓存；
   正在运行的实例不受影响，重启后生效；
3. 确认 `/var/lib/bas/engines` 存在且属主为 `bas:beangle`；没有时执行
   `sudo -u bas -H basctl init /var/lib/bas`；
4. 旧实例目录里的 `engines/`、复制的 `lib` 会随实例目录重建清理；
5. 清理旧 Tomcat 缓存时先 `chmod -R u+w engines/tomcat-<version>`，再删除；
   同一版本但 zip 变化会明确报错，不会静默覆盖只读缓存；
6. 验证版本：

   ```sh
   basctl version
   basagent version
   ```

## 验证

```text
dub test：159 passed
release 构建：通过
basctl version：basctl 0.0.7
basagent version：basagent 0.0.7
```
