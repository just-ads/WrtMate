import { common } from '@kit.AbilityKit'
import { AppIcon, Icon } from '../components/AppIcon'
import { foreground } from '../Foreground'
import { ManagementAccess } from '../web/OpenWrtAuthManager'
import { isRpcUnavailable, rpcMessage } from '../web/LuciProtocol'
import { Assignment, conflict, EditState, Host, listBindings, matchHost, prepareEdit, readHosts, readLeases, saveEdit } from './Dhcp'
import { KnownDevice, mergeDevices } from './KnownDevices'
import { localAddress } from './LocalAddress'
import { LanDevice, readLan, readNames } from './Neighbors'

@Styles
function deviceCard() {
  .width('100%')
  .padding({ top: 4, bottom: 4, left: 14, right: 14 })
  .borderRadius(16)
  .backgroundColor($r('app.color.surface'))
}

@Extend(TextInput)
function deviceInput() {
  .height(42).layoutWeight(1).padding(0).fontSize(14).textAlign(TextAlign.End)
  .backgroundColor(Color.Transparent).fontColor($r('app.color.wb_ink')).enableAutoFill(false)
  .placeholderColor($r('app.color.wb_sub'))
}

@Component
export struct Devices {
  access?: ManagementAccess
  @Prop @Watch('restart') nodeName: string
  @Prop @Watch('returnToList') active: boolean
  @Prop @Watch('networkChanged') networkTick: number
  @Prop bottomInset: number = 0

  @State private sheet: boolean = false
  @State private rows: KnownDevice[] = []
  @State private localMac: string = ''
  @State private loading: boolean = false
  @State private error: string = ''
  @State private notice: string = ''
  @State private client: KnownDevice | undefined = undefined
  @State private ready: boolean = false
  @State private reviewed: boolean = false
  @State private saving: boolean = false
  @State private saved: boolean = false
  @State private note: string = ''
  @State private originalNote: string = ''
  @State private hostname: string = ''
  @State private originalName: string = ''
  @State private fixed: boolean = false
  @State private ip: string = ''
  @State private reserved: string = ''
  private edit?: EditState
  private generation: number = 0
  private reviewedAt: number = 0
  private refreshedAt: number = 0
  private timer: number = -1
  private visible: boolean = false
  private interrupted: boolean = false
  private receivedLeases: boolean = false
  private receivedBindings: boolean = false

  private readonly visibilityChanged = (active: boolean): void => {
    if (!this.active || this.client) {
      return
    }
    if (active) {
      this.refresh()
    } else {
      this.generation++
      clearTimeout(this.timer)
      this.loading = false
    }
  }

  aboutToAppear(): void {
    foreground.subscribe(this.visibilityChanged)
    this.visible = true
    this.restart()
  }

  aboutToDisappear(): void {
    foreground.unsubscribe(this.visibilityChanged)
    this.visible = false
    this.restart()
  }

  private invalidate(): void {
    this.generation++
    clearTimeout(this.timer)
    this.loading = false
    this.error = ''
    this.notice = ''
    this.ready = false
    this.reviewed = false
    this.saved = false
    this.saving = false
    this.edit = undefined
    this.reserved = ''
    this.note = ''
    this.originalNote = ''
    this.hostname = ''
    this.originalName = ''
    this.fixed = false
    this.ip = ''
  }

  private restart(): void {
    this.rows = []
    this.receivedLeases = false
    this.receivedBindings = false
    this.networkChanged()
  }

  private networkChanged(): void {
    this.localMac = ''
    this.returnToList()
  }

  private returnToList(): void {
    this.interrupted = this.interrupted || this.saving
    this.sheet = false
    this.invalidate()
    this.client = undefined
    if (this.visible && this.active) {
      if (this.interrupted) {
        this.notice = '操作中断，保存或应用结果未确认。若已临时应用但未获确认，路由器将尝试自动回滚。请等待 90 秒后重新读取 DHCP 配置核对。'
        this.interrupted = false
      }
      this.refresh()
    }
  }

  private valid(token: number, access: ManagementAccess): boolean {
    return this.visible && this.active && token === this.generation && this.access === access
  }

  private closeEditor(action?: SheetDismiss): void {
    if (this.saving) {
      return
    }
    if (this.reviewed) {
      this.reviewed = false
      return
    }
    action?.dismiss()
    if (this.client) this.returnToList()
  }

  private onlineCount(): number {
    return this.rows.filter((item: KnownDevice) => item.online).length
  }

  private async refresh(): Promise<void> {
    const access = this.access
    if (!access) {
      this.error = '请先登录当前节点'
      return
    }
    const token = this.generation
    if (!foreground.active || !this.valid(token, access) || this.client || this.loading) {
      return
    }
    clearTimeout(this.timer)
    this.refreshedAt = Date.now()
    this.loading = true
    try {
      const lan = await readLan(access, undefined, () => this.valid(token, access))
      if (!this.valid(token, access)) {
        return
      }
      const here = await localAddress(access, lan.gateway, lan.prefix)
      if (!this.valid(token, access)) {
        return
      }
      const warnings: string[] = []
      let leases: LanDevice[] | undefined = undefined
      let hosts: Host[] | undefined = undefined
      // An unsupported source can be absent from the outset. Losing a source
      // we already displayed is not evidence that its devices disappeared.
      try {
        leases = await readLeases(access)
      } catch (error) {
        if (this.rows.length && (this.receivedLeases || !isRpcUnavailable(error as Error))) {
          throw error as Error
        }
        warnings.push(rpcMessage((error as Error).message, '无法读取租约：'))
      }
      if (!this.valid(token, access)) {
        return
      }
      try {
        hosts = await listBindings(access)
      } catch (error) {
        if (this.rows.length && (this.receivedBindings || !isRpcUnavailable(error as Error))) {
          throw error as Error
        }
        warnings.push(rpcMessage((error as Error).message, '无法读取静态绑定：'))
      }
      if (!this.valid(token, access)) {
        return
      }
      try {
        await readNames(access, lan.occupied)
      } catch (error) {
        warnings.push(rpcMessage((error as Error).message, '设备名称不可用：'))
      }
      if (!this.valid(token, access)) {
        return
      }
      const next = mergeDevices(lan, leases ?? [], hosts ?? [], this.rows)
      this.receivedLeases = leases !== undefined
      this.receivedBindings = hosts !== undefined
      const matches = lan.online.filter((item: LanDevice) => item.ip === here)
      if (matches.length === 1 && !lan.occupied.some((item: LanDevice) =>
        item.ip === here && item.mac !== matches[0].mac)) {
        this.localMac = matches[0].mac
        const index = next.findIndex((item: KnownDevice) => item.mac === this.localMac)
        if (index > 0) {
          next.unshift(next.splice(index, 1)[0])
        }
      } else {
        this.localMac = ''
      }
      this.rows = next
      this.error = Array.from(new Set(warnings)).join('；')
    } catch (error) {
      if (this.valid(token, access)) {
        this.error = rpcMessage((error as Error).message, this.rows.length ? '刷新失败，保留上次结果：' : '无法读取设备：')
      }
    } finally {
      if (this.valid(token, access)) {
        this.loading = false
        this.timer = setTimeout(() => {
          if (this.valid(token, access)) {
            this.refresh()
          }
        }, 3000)
      }
    }
  }

  private async open(client: KnownDevice): Promise<void> {
    const access = this.access
    if (!access || !this.visible || !this.active || this.saving || (this.client && (this.loading || this.ready))) {
      return
    }
    this.invalidate()
    const token = this.generation
    this.client = client
    this.sheet = true
    this.loading = true
    try {
      const hosts = await readHosts(access)
      if (!this.valid(token, access)) {
        return
      }
      const host: Host | undefined = matchHost(hosts, client.mac)
      this.note = host?.note ?? ''
      this.originalNote = this.note
      this.hostname = host?.name ?? ''
      this.originalName = this.hostname
      this.fixed = !!host?.ip
      this.ip = host?.ip || client.ip
      this.reserved = host?.ip || '动态分配'
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext
      const edit = await prepareEdit(context, access, client, hosts, () => this.valid(token, access), !client.online)
      if (this.valid(token, access)) {
        this.edit = edit
        this.ready = true
      }
    } catch (error) {
      if (this.valid(token, access)) {
        this.error = rpcMessage((error as Error).message, '当前仅可查看，无法核对配置、占用或权限：')
      }
    } finally {
      if (this.valid(token, access)) {
        this.loading = false
      }
    }
  }

  private draft(): Assignment {
    const note = this.note === this.originalNote ? this.originalNote : this.note.trim()
    return { note, name: this.hostname, ip: this.fixed ? this.ip : '' }
  }

  private validation(): string {
    if (this.fixed && !this.ip) {
      return '请输入需要预留的 IPv4。'
    }
    return this.edit ? conflict(this.edit, this.draft()) : ''
  }

  private changed(): boolean {
    const before = this.edit?.current
    const draft = this.draft()
    return draft.note !== (before?.note ?? '') || draft.name !== (before?.name ?? '') || draft.ip !== (before?.ip ?? '')
  }

  private async submit(): Promise<void> {
    const token = this.generation
    const access = this.access
    const edit = this.edit
    if (!access || !edit || !this.valid(token, access) || !this.ready || this.saving || !this.reviewed ||
      Date.now() - this.reviewedAt < 450 || !this.changed() || this.validation()) {
      return
    }
    this.saving = true
    const draft = this.draft()
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext
      await saveEdit(context, access, edit, draft, () => this.valid(token, access))
      if (this.valid(token, access)) {
        this.note = draft.note
        this.reserved = draft.ip || '动态分配'
        this.saved = true
        this.notice = '已保存并应用。固定 IPv4 或恢复动态分配可能需要设备续租后生效。'
      }
    } catch (error) {
      if (this.valid(token, access)) {
        this.error = (error as Error).message
      }
    } finally {
      if (this.valid(token, access)) {
        this.ready = false
        this.reviewed = false
        this.saving = false
      }
    }
  }

  @Builder
  private header() {
    Row({ space: 8 }) {
      Text('已知设备').layoutWeight(1).fontSize(16).fontWeight(FontWeight.Bold).fontColor($r('app.color.wb_ink'))
      Text(`${this.onlineCount()} 台在线`).fontSize(12).fontColor($r('app.color.wb_sub'))
      Button({ type: ButtonType.Circle }) {
        AppIcon(Icon.Refresh, 18, $r('app.color.wb_sub'))
      }.width(36).height(36).backgroundColor(Color.Transparent).accessibilityText('刷新设备列表')
        .enabled(!this.loading).onClick(() => {
          if (Date.now() - this.refreshedAt >= 1000) this.refresh()
        })
    }.width('100%')
  }

  @Builder
  private divider() {
    Divider().strokeWidth(1).color($r('app.color.wb_line'))
  }

  @Builder
  private clientRow(item: KnownDevice) {
    Row({ space: 8 }) {
      Column({ space: 4 }) {
        Row({ space: 6 }) {
          Text(item.name || '未命名设备').fontSize(15).fontWeight(FontWeight.Bold)
            .fontColor($r('app.color.wb_ink')).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).flexShrink(1)
          if (item.mac === this.localMac) {
            Text('本机').fontSize(11).fontWeight(FontWeight.Medium).fontColor($r('app.color.wb_link'))
              .padding({ top: 2, bottom: 2, left: 6, right: 6 }).borderRadius(6).backgroundColor($r('app.color.wb_soft'))
          }
        }.width('100%')
        Text(item.mac).fontSize(11).fontColor($r('app.color.wb_sub'))
        Text(item.online ? '在线' : '离线（估算）').fontSize(11)
          .fontColor(item.online ? $r('app.color.wb_green') : $r('app.color.wb_sub'))
      }.alignItems(HorizontalAlign.Start).layoutWeight(1)
      Column({ space: 4 }) {
        Text(item.ip || '无 IPv4').fontSize(13).fontColor($r('app.color.wb_ink'))
        if (item.reserved && item.reserved !== item.ip) {
          Text(`待续租 · ${item.reserved}`).fontSize(11).fontWeight(FontWeight.Medium).fontColor($r('app.color.wb_amber'))
        } else {
          Text(item.reserved ? '固定 IP' : '动态 IP').fontSize(11)
            .fontColor(item.reserved ? $r('app.color.wb_green') : $r('app.color.wb_sub'))
        }
      }.alignItems(HorizontalAlign.End).constraintSize({ maxWidth: '48%' })
      AppIcon(Icon.ChevronRight, 16, $r('app.color.wb_sub'))
    }.width('100%').constraintSize({ minHeight: 72 }).padding({ top: 8, bottom: 8 })
      .accessibilityGroup(true).accessibilityDescription('编辑设备').onClick(() => this.open(item))
  }

  @Builder
  private list() {
    if (this.rows.length) {
      Column() {
        ForEach(this.rows, (item: KnownDevice, index: number) => {
          if (index > 0) {
            this.divider()
          }
          this.clientRow(item)
        }, (item: KnownDevice, index: number) => `${index}/${item.mac}/${item.ip}/${item.reserved}/${item.online}/${item.missed}/${item.name}`)
      }.deviceCard()
    } else if (!this.error) {
      Text(this.loading ? '正在读取设备…' : '暂无已知设备').fontSize(14).fontColor($r('app.color.wb_sub'))
    }
    Text('点选设备可修改路由器备注、DHCP 主机名或固定 IP。\n包含 LAN 邻居、DHCP 租约和静态绑定。根据邻居表估算在线状态，可能遗漏静默设备。')
      .fontSize(12).lineHeight(19).fontColor($r('app.color.wb_sub')).width('100%')
  }

  @Builder
  private form() {
    Column() {
      Row({ space: 10 }) {
        Text('路由器备注').fontSize(13).fontColor($r('app.color.wb_ink'))
        TextInput({ text: this.note, placeholder: '支持中文，最多 64 个字符' })
          .deviceInput().accessibilityText('路由器备注').onChange((value: string) => { this.note = value })
      }.width('100%').constraintSize({ minHeight: 48 })
      this.divider()
      Row({ space: 10 }) {
        Text('DHCP 主机名').fontSize(13).fontColor($r('app.color.wb_ink'))
        TextInput({ text: this.hostname, placeholder: '留空恢复设备上报名称' })
          .deviceInput().accessibilityText('DHCP 主机名').onChange((value: string) => { this.hostname = value })
      }.width('100%').constraintSize({ minHeight: 48 })
      this.divider()
      Row() {
        Text('固定 IP').fontSize(13).fontColor($r('app.color.wb_ink')).layoutWeight(1)
        Toggle({ type: ToggleType.Switch, isOn: this.fixed }).width(40).height(24).selectedColor($r('app.color.wb_blue'))
          .accessibilityText('固定 IPv4').onChange((value: boolean) => { this.fixed = value })
      }.width('100%').constraintSize({ minHeight: 48 })
      if (this.fixed) {
        this.divider()
        Row({ space: 10 }) {
          Text('IPv4 地址').fontSize(13).fontColor($r('app.color.wb_ink'))
          TextInput({ text: this.ip, placeholder: '预留 IPv4 地址' })
            .deviceInput().accessibilityText('预留 IPv4 地址').onChange((value: string) => { this.ip = value })
        }.width('100%').constraintSize({ minHeight: 48 })
      }
    }.deviceCard()
    Text(`主机名可用英文字母、数字和短横线，留空恢复设备上报名称。关闭固定 IP 恢复动态分配。\nLAN 网关 ${this.edit?.lan.gateway}/${this.edit?.lan.prefix}`)
      .fontSize(13).lineHeight(21).fontColor($r('app.color.wb_sub'))
    if (this.validation()) {
      this.problem(this.validation())
    }
    Button('核对变更').width('100%').height(44)
      .fontColor(this.changed() && !this.validation() ? Color.White : $r('app.color.wb_sub'))
      .backgroundColor(this.changed() && !this.validation() ? $r('app.color.wb_blue') : $r('app.color.wb_chip'))
      .enabled(this.changed() && !this.validation()).onClick(() => {
        this.reviewedAt = Date.now()
        this.reviewed = true
      })
  }

  @Builder
  private problem(message: string) {
    Text(message).fontSize(13).lineHeight(21).fontColor($r('app.color.wb_red')).width('100%')
      .padding(12).borderRadius(12).backgroundColor($r('app.color.wb_pink'))
  }

  @Builder
  private change(label: string, before: string, after: string) {
    Column({ space: 4 }) {
      Text(`${label} · 原值：${before}`).fontSize(12).fontColor($r('app.color.wb_sub')).wordBreak(WordBreak.BREAK_ALL)
      Text(after).fontSize(14).fontWeight(FontWeight.Bold).fontColor($r('app.color.wb_link')).wordBreak(WordBreak.BREAK_ALL)
    }.alignItems(HorizontalAlign.Start).width('100%').padding({ top: 13, bottom: 13 })
  }

  @Builder
  private review() {
    Column() {
      this.change('路由器备注', this.originalNote || '无', this.draft().note || '无')
      this.divider()
      this.change('DHCP 主机名', this.originalName || '设备上报', this.hostname || '设备上报')
      this.divider()
      this.change('预留 IPv4', this.reserved, this.draft().ip || '动态分配')
    }.deviceCard()
    Text('按 MAC 地址保存并应用 DHCP 配置。设备可能需要重新获取租约，当前 IP 不会立即改变。')
      .fontSize(13).lineHeight(21).fontColor($r('app.color.wb_amber')).width('100%')
      .padding(12).borderRadius(12).backgroundColor($r('app.color.wb_sand'))
    Button(this.saving ? '正在复核并保存…' : '确认写入并应用').width('100%').height(44)
      .fontColor(Color.White).backgroundColor($r('app.color.wb_blue')).enabled(!this.saving).onClick(() => this.submit())
    Button('返回修改').width('100%').height(44).backgroundColor($r('app.color.wb_chip'))
      .fontColor($r('app.color.wb_ink')).enabled(!this.saving).onClick(() => this.closeEditor())
  }

  @Builder
  private identity() {
    Column({ space: 5 }) {
      Row({ space: 10 }) {
        Stack() {
          AppIcon(Icon.Devices, 19, $r('app.color.wb_green'))
        }.width(34).height(34).borderRadius(10).backgroundColor($r('app.color.wb_mint'))
        Text(this.client?.name || '未命名设备').layoutWeight(1).fontSize(15).fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.wb_ink')).wordBreak(WordBreak.BREAK_ALL)
      }.width('100%')
      Text(`${this.client?.online && !this.client?.missed ? '当前 IP' : '最近 IP'}　${this.client?.ip || '未知'}`)
        .fontSize(12).fontColor($r('app.color.wb_sub'))
      Text(`MAC　${this.client?.mac || ''}`).fontSize(12).fontColor($r('app.color.wb_sub'))
      if (this.reserved && !this.ready) {
        Text(`预留地址　${this.reserved}`).fontSize(13).fontColor($r('app.color.wb_ink'))
        Text(`路由器备注　${(this.saved ? this.note : this.originalNote) || '无'}`)
          .fontSize(13).fontColor($r('app.color.wb_ink')).wordBreak(WordBreak.BREAK_ALL)
        Text(`DHCP 主机名　${(this.saved ? this.hostname : this.originalName) || '设备上报'}`)
          .fontSize(13).fontColor($r('app.color.wb_ink')).wordBreak(WordBreak.BREAK_ALL)
      }
    }.alignItems(HorizontalAlign.Start).width('100%').padding(12).borderRadius(16).backgroundColor($r('app.color.surface'))
  }

  @Builder
  private editor() {
    Scroll() {
      Column({ space: 10 }) {
        Row() {
          Text(this.reviewed ? '确认写入路由器？' : '编辑设备').layoutWeight(1).fontSize(18)
            .fontWeight(FontWeight.Bold).fontColor($r('app.color.wb_ink'))
          Button({ type: ButtonType.Circle }) {
            AppIcon(Icon.Close, 20, $r('app.color.wb_ink'))
          }.width(44).height(44).backgroundColor(Color.Transparent).enabled(!this.saving)
            .accessibilityText(this.reviewed ? '返回修改' : '关闭编辑').onClick(() => this.closeEditor())
        }.width('100%')
        this.identity()
        Text(this.ready && !this.reviewed ? `修改 ${this.nodeName} 的 DHCP 设置。LuCI 不一定显示路由器备注。` :
          `${this.nodeName} · DHCP`).fontSize(13).lineHeight(21).fontColor($r('app.color.wb_sub'))
        if (this.loading) {
          Text('正在读取 DHCP 配置并核对权限…').fontSize(13).fontColor($r('app.color.wb_sub'))
        } else if (this.ready) {
          if (this.reviewed) {
            this.review()
          } else {
            this.form()
          }
        } else if (this.error) {
          this.problem(this.error)
        }
        if (this.notice) {
          Text(this.notice).fontSize(13).lineHeight(21).fontColor($r('app.color.wb_green')).width('100%')
            .padding(12).borderRadius(12).backgroundColor($r('app.color.wb_mint'))
        }
        if (this.client && !this.loading && !this.ready) {
          Button('重新读取配置').width('100%').height(44).fontColor($r('app.color.wb_ink'))
            .backgroundColor($r('app.color.wb_chip')).onClick(() => {
              if (this.client) {
                this.open(this.client)
              }
            })
        }
      }.alignItems(HorizontalAlign.Start).width('100%').padding({ left: 16, right: 16, bottom: 28 + this.bottomInset })
    }.width('100%').height('100%').align(Alignment.Top).scrollBar(BarState.Auto)
  }

  build() {
    Scroll() {
      Column({ space: 12 }) {
        this.header()
        if (!this.client && this.notice) {
          Text(this.notice).fontSize(13).lineHeight(21).fontColor($r('app.color.wb_amber')).width('100%')
            .padding(12).borderRadius(12).backgroundColor($r('app.color.wb_sand'))
        }
        if (!this.client && this.error) {
          this.problem(this.error)
        }
        this.list()
      }.width('100%').padding({ left: 16, right: 16, bottom: 22 })
    }.width('100%').height('100%').align(Alignment.Top).scrollBar(BarState.Auto)
      .bindSheet($$this.sheet, this.editor, { height: SheetSize.FIT_CONTENT, preferType: SheetType.BOTTOM, dragBar: true, showClose: false,
        backgroundColor: $r('app.color.canvas'), onWillDismiss: (action: SheetDismiss) => this.closeEditor(action) })
  }
}
