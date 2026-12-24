# HarmonyOS UI 图标规范

仅适用于 HarmonyOS 应用内 UI，不含启动图。统一使用 Tabler Icons 的 outline 线框图标（`@tabler/icons-webfont@3.34.1`），保留 MIT 许可证原文。不要用普通字符或服务名首字代替图标，也不要手改字体文件。

## 查找与维护图标

唯一清单是 `entry/src/main/ets/components/AppIcon.ets` 中的 `export enum Icon`。只支持当前版本 outline 字体已有的字形。在 [3.34.1 的 dist/tabler-icons.css](https://unpkg.com/@tabler/icons-webfont@3.34.1/dist/tabler-icons.css) 中搜索类名，按 `content` 读取码点。例如 `.ti-chevron-left:before` 对应 `\ea60`，写成：

```ts
export enum Icon {
  ChevronLeft = '\uea60',
}
```

每行一个成员，名称用 PascalCase，值用单引号包裹 `\u` 加四位十六进制数字。名称和码点均不得重复，仅末项可省略逗号。

- **新增**：先查清单复用已有成员；没有时查 CSS、添加成员、重新生成资源，再接入页面。
- **删除**：移除所有引用，删除枚举成员，重新生成资源。
- **升级**：核实新版本归档的 SHA-512，更新脚本锁定的包版本和摘要，同步本文版本和 CSS 链接。按新版本 CSS 逐项核对码点，重新生成资源并检查所有图标。

## 生成与检查

需要 Python 3.9+（带 pip）和 npm，并能访问 npm、PyPI 或使用已有缓存。在项目根目录执行：

```sh
python3 scripts/build_icons.py
python3 scripts/build_icons.py --check
```

第一条命令在临时目录中运行 `npm pack`、校验归档 SHA-512，并临时安装 `fonttools==4.60.2`，不改全局环境。生成以下资源：

- `entry/src/main/resources/rawfile/fonts/tabler-outline.ttf`
- `entry/src/main/resources/rawfile/fonts/tabler-LICENSE.txt`

`--check` 只校验已有资源是否同步，不改写文件。退出码非零表示异常，按提示修正后再检查。

## ArkUI 接入与验收

在 `entry/src/main/ets/pages/Index.ets` 中注册字体，字体族使用 `ICON_FONT`。页面通过 `AppIcon` 指定图标、尺寸和主题色：

```ts
AppIcon(Icon.ChevronLeft, 23, $r('app.color.ink'))
```

服务图标统一调用 `serviceIcon(s)`：`luci` → `Icon.Router`，`mihomo` → `Icon.Route`，`lucky` → `Icon.CloudNetwork`，自定义服务 → `Icon.World`。

- 在浅色、深色主题下检查对比度、对齐和尺寸，确认无缺字方框或裁切。使用主题色资源，不写死颜色。
- 纯图标按钮在可点击控件上提供描述操作的无障碍文本；装饰图标不重复朗读。Web 返回按钮仍调用 `onHome`，系统返回行为不变。
- 提交前确认 `--check` 通过。将 `AppIcon.ets`、相关调用处及上述字体和许可证的变更一并提交；升级时同时提交生成脚本和规范的变更。
