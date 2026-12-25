import { common } from '@kit.AbilityKit'
import { systemDateTime } from '@kit.BasicServicesKit'
import { AppIcon, Icon } from '../components/AppIcon'
import { foreground } from '../Foreground'
import { ManagementAccess } from '../web/OpenWrtAuthManager'
import { isRpcUnavailable, rpcMessage } from '../web/LuciProtocol'
import { Assignment, conflict, deleteBinding, Host, listBindings, matchHost, prepareEdit, readHosts, readLeases, saveEdit } from './Dhcp'
import { DeviceHistory, deviceDisplayName, forgetDevice, KnownDevice, mergeDevices } from './KnownDevices'
import { DeviceStore } from './DeviceStore'
import { ipv4, localAddress } from './LocalAddress'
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
  @State private deleting: boolean = false
  @State private saving: boolean = false
  @State private saved: boolean = false
  @State private note: string = ''
  @State private originalNote: string = ''
  @State private alias: string = ''
  @State private originalName: string = ''
  @State private fixed: boolean = false
  @State private ip: string = ''
  @State private reserved: string = ''
  private hosts?: Host[]
  private binding?: Host
  private store?: DeviceStore
  private history?: DeviceHistory
  private routerId: string = ''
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
    this.deleting = false
    this.saved = false
    this.saving = false
    this.hosts = undefined
    this.binding = undefined
    this.reserved = ''
    this.note = ''
    this.originalNote = ''
    this.alias = ''
    this.originalName = ''
    this.fixed = false
    this.ip = ''
  }

  private restart(): void {
    this.rows = []
    this.history = undefined
    this.store = undefined
    this.routerId = ''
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
      this.deleting = false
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
      if (!this.store || !this.history || this.routerId !== access.service.routerId) {
        this.rows = []
        const context = this.getUIContext().getHostContext() as common.UIAbilityContext
        const store = new DeviceStore(context, access.service.routerId)
        this.history = store.load()
        this.store = store
        this.routerId = access.service.routerId
        this.rows = this.history.rows
      }
      const store = this.store
      const history = this.history
      const lan = await readLan(access, undefined, () => this.valid(token, access))
      const sampledAt = systemDateTime.getUptime(systemDateTime.TimeType.STARTUP)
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
      const merged = mergeDevices(lan, leases ?? [], hosts ?? [], history, sampledAt)
      const next = merged.rows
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
      await store.save(merged)
      if (!this.valid(token, access)) return
      this.history = merged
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
    if (!access || access.service.routerId !== this.routerId || !this.visible || !this.active || this.saving ||
      (this.client && (this.loading || this.ready))) {
      return
    }
    this.invalidate()
    const token = this.generation
    this.client = client
    this.note = client.note
    this.originalNote = client.note
    this.alias = client.alias
    this.originalName = client.alias
    this.sheet = true
    this.loading = true
    try {
      const hosts = await readHosts(access)
      if (!this.valid(token, access)) {
        return
      }
      const host = matchHost(hosts, client.mac)
      this.binding = host
      this.hosts = hosts
      this.fixed = !!host?.ip
      this.ip = host?.ip || client.ip
      this.reserved = host?.ip || '动态分配'
    } catch (error) {
      if (this.valid(token, access)) {
        this.error = `仅可编辑本地名称和备注，无法更改固定 IP 或删除设备：${(error as Error).message}`
      }
    } finally {
      if (this.valid(token, access)) {
        this.loading = false
        this.ready = true
      }
    }
  }

  private draftNote(): string {
    return this.note === this.originalNote ? this.originalNote : this.note.trim()
  }

  private bindingChanged(): boolean {
    return this.fixed !== !!this.binding?.ip || (this.fixed && this.ip !== this.binding?.ip)
  }

  private validation(): string {
    const fields = [this.alias.trim(), this.draftNote()]
    if (fields.some((text: string, index: number) => text !== (index === 0 ? this.originalName : this.originalNote) &&
      (Array.from(text).length > 64 || /[\u0000-\u001f\u007f-\u009f\u2028\u2029]/.test(text)))) {
      return '名称和备注各限 64 个字符，不能包含换行或控制字符。'
    }
    return this.fixed && ipv4(this.ip) < 0 ? '请输入有效的 IPv4 地址。' : ''
  }

  private changed(): boolean {
    return this.draftNote() !== this.originalNote || this.alias.trim() !== this.originalName || this.bindingChanged()
  }

  private reviewChanges(deleting: boolean): void {
    this.deleting = deleting
    this.reviewedAt = Date.now()
    this.reviewed = true
  }

  private async updateBinding(access: ManagementAccess, client: KnownDevice, valid: () => boolean): Promise<void> {
    if (!this.hosts) throw new Error('请先重新读取 DHCP 配置')
    if (this.deleting || !this.fixed) {
      await deleteBinding(access, client.mac, this.binding, valid)
      return
    }
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext
    const draft: Assignment = { ip: this.ip }
    const edit = await prepareEdit(context, access, client, this.hosts, valid, !client.online)
    const problem = conflict(edit, draft)
    if (problem) throw new Error(problem)
    if (valid()) await saveEdit(context, access, edit, draft, valid)
  }

  private async submit(): Promise<void> {
    const token = this.generation
    const access = this.access
    const client = this.client
    const store = this.store
    const history = this.history
    if (!access || !client || !store || !history || access.service.routerId !== this.routerId ||
      !this.valid(token, access) || !this.ready || this.saving || !this.reviewed ||
      Date.now() - this.reviewedAt < 450 || (!this.deleting && (!this.changed() || this.validation()))) {
      return
    }
    this.saving = true
    this.error = ''
    const valid = (): boolean => this.valid(token, access)
    const changedIP = this.bindingChanged()
    let applied = false
    try {
      if (this.deleting || changedIP) {
        await this.updateBinding(access, client, valid)
        if (!valid()) return
        applied = !this.deleting || !!this.binding
      }
      const updated: KnownDevice = { mac: client.mac, name: client.name, ip: client.ip, online: client.online,
        nameFromDhcp: client.nameFromDhcp, missed: client.missed, note: this.draftNote(), alias: this.alias.trim(),
        reserved: this.hosts ? (this.fixed ? this.ip : '') : client.reserved }
      const next: DeviceHistory = this.deleting ? forgetDevice(history, client) : {
        rows: history.rows.map((row: KnownDevice) => row.mac === client.mac ? updated : row),
        removed: history.removed, lastSeen: history.lastSeen
      }
      await store.save(next)
      if (!valid()) return
      this.history = next
      this.rows = next.rows
      if (this.deleting) {
        this.saving = false
        this.returnToList()
        return
      }
      this.client = updated
      this.note = updated.note
      this.alias = updated.alias
      if (this.hosts) this.reserved = updated.reserved || '动态分配'
      this.saved = true
      this.notice = changedIP ? '已保存并应用。设备可能需要续租后才会更换 IP。' : '已保存到本机。'
    } catch (error) {
      if (this.valid(token, access)) {
        this.error = (applied ? '路由器已应用变更，但本地保存失败：' : '') + (error as Error).message
      }
    } finally {
      if (this.valid(token, access)) {
        this.ready = false
        this.reviewed = false
        this.deleting = false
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
          Text(deviceDisplayName(item)).fontSize(15).fontWeight(FontWeight.Bold)
            .fontColor($r('app.color.wb_ink')).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).flexShrink(1)
          if (item.mac === this.localMac) {
            Text('本机').fontSize(11).fontWeight(FontWeight.Medium).fontColor($r('app.color.wb_link'))
              .padding({ top: 2, bottom: 2, left: 6, right: 6 }).borderRadius(6).backgroundColor($r('app.color.wb_soft'))
          }
        }.width('100%')
        Text(item.mac).fontSize(11).fontColor($r('app.color.wb_sub'))
        Text(item.online ? '在线' : '离线').fontSize(11)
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
        }, (item: KnownDevice, index: number) => JSON.stringify([index, item]))
      }.deviceCard()
    } else if (!this.error) {
      Text(this.loading ? '正在读取设备…' : '暂无已知设备').fontSize(14).fontColor($r('app.color.wb_sub'))
    }
  }

  @Builder
  private form() {
    Column() {
      Row({ space: 10 }) {
        Text('本地备注').fontSize(13).fontColor($r('app.color.wb_ink'))
        TextInput({ text: this.note, placeholder: '支持中文，最多 64 个字符' })
          .deviceInput().accessibilityText('本地备注').onChange((value: string) => { this.note = value })
      }.width('100%').constraintSize({ minHeight: 48 })
      this.divider()
      Row({ space: 10 }) {
        Text('本地名称').fontSize(13).fontColor($r('app.color.wb_ink'))
        TextInput({ text: this.alias, placeholder: '留空优先使用 DHCP 主机名' })
          .deviceInput().accessibilityText('本地名称').onChange((value: string) => { this.alias = value })
      }.width('100%').constraintSize({ minHeight: 48 })
      if (this.hosts) {
        this.divider()
        Row() {
          Text('固定 IP').fontSize(13).fontColor($r('app.color.wb_ink')).layoutWeight(1)
          Toggle({ type: ToggleType.Switch, isOn: this.fixed }).width(40).height(24).selectedColor($r('app.color.wb_blue'))
            .accessibilityText('固定 IPv4').onChange((value: boolean) => { this.fixed = value })
        }.width('100%').constraintSize({ minHeight: 48 })
      }
      if (this.fixed) {
        this.divider()
        Row({ space: 10 }) {
          Text('IPv4 地址').fontSize(13).fontColor($r('app.color.wb_ink'))
          TextInput({ text: this.ip, placeholder: '预留 IPv4 地址' })
            .deviceInput().accessibilityText('预留 IPv4 地址').onChange((value: string) => { this.ip = value })
        }.width('100%').constraintSize({ minHeight: 48 })
      }
    }.deviceCard()
    if (this.error) {
      this.problem(this.error)
    } else if (this.binding?.ip) {
      Text('关闭固定 IP 会删除路由器上的整条 DHCP 记录。').fontSize(13).lineHeight(21).fontColor($r('app.color.wb_amber'))
    }
    if (this.validation()) {
      this.problem(this.validation())
    }
    Button('核对变更').width('100%').height(44)
      .fontColor(this.changed() && !this.validation() ? Color.White : $r('app.color.wb_sub'))
      .backgroundColor(this.changed() && !this.validation() ? $r('app.color.wb_blue') : $r('app.color.wb_chip'))
      .enabled(this.changed() && !this.validation()).onClick(() => this.reviewChanges(false))
    if (this.hosts) {
      Button('删除设备').width('100%').height(44).fontColor($r('app.color.wb_red'))
        .backgroundColor($r('app.color.wb_pink')).onClick(() => this.reviewChanges(true))
    }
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

  private reviewMessage(): string {
    const removal = '路由器上该设备的整条 DHCP 记录将被删除，包括主机名、备注和其他设置。'
    if (this.deleting) {
      return (this.binding ? removal : '当前未找到对应的 DHCP 记录。') +
        '本机将清除设备历史、名称和备注。设备重新上线时会再次显示。'
    }
    if (!this.bindingChanged()) return '仅保存到本机，不更改路由器配置。'
    return this.fixed ? '将按 MAC 地址设置固定 IP。设备可能需要续租后才会更换 IP。' : removal + '本地设备记录会保留。'
  }

  @Builder
  private review() {
    if (!this.deleting) {
      Column() {
        this.change('本地备注', this.originalNote || '无', this.draftNote() || '无')
        this.divider()
        this.change('本地名称', this.originalName || '未设置', this.alias.trim() || '未设置')
        if (this.bindingChanged()) {
          this.divider()
          this.change('预留 IPv4', this.reserved, this.fixed ? this.ip : '动态分配')
        }
      }.deviceCard()
    }
    Text(this.reviewMessage())
      .fontSize(13).lineHeight(21).fontColor($r('app.color.wb_amber')).width('100%')
      .padding(12).borderRadius(12).backgroundColor($r('app.color.wb_sand'))
    Button(this.saving ? '正在处理…' : this.deleting ? '确认删除设备' :
      !this.bindingChanged() ? '确认保存到本机' : this.fixed ? '确认写入并应用' : '确认删除 DHCP 记录')
      .width('100%').height(44).fontColor(Color.White)
      .backgroundColor(this.deleting || (this.bindingChanged() && !this.fixed) ? $r('app.color.wb_red') : $r('app.color.wb_blue'))
      .enabled(!this.saving).onClick(() => this.submit())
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
        Text(deviceDisplayName(this.client)).layoutWeight(1).fontSize(15).fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.wb_ink')).wordBreak(WordBreak.BREAK_ALL)
      }.width('100%')
      Text(`${this.client?.online && !this.client?.missed ? '当前 IP' : '最近 IP'}　${this.client?.ip || '未知'}`)
        .fontSize(12).fontColor($r('app.color.wb_sub'))
      Text(`MAC　${this.client?.mac || ''}`).fontSize(12).fontColor($r('app.color.wb_sub'))
      if (this.reserved && (!this.ready || this.deleting)) {
        Text(`预留地址　${this.reserved}`).fontSize(13).fontColor($r('app.color.wb_ink'))
      }
      if (this.saved) {
        Text(`本地备注　${this.note || '无'}`)
          .fontSize(13).fontColor($r('app.color.wb_ink')).wordBreak(WordBreak.BREAK_ALL)
        Text(`本地名称　${this.alias || '未设置'}`)
          .fontSize(13).fontColor($r('app.color.wb_ink')).wordBreak(WordBreak.BREAK_ALL)
      }
    }.alignItems(HorizontalAlign.Start).width('100%').padding(12).borderRadius(16).backgroundColor($r('app.color.surface'))
  }

  @Builder
  private editor() {
    Scroll() {
      Column({ space: 10 }) {
        Row() {
          Text(this.deleting ? '确认删除设备？' : this.reviewed ? '确认变更' : '编辑设备').layoutWeight(1).fontSize(18)
            .fontWeight(FontWeight.Bold).fontColor($r('app.color.wb_ink'))
          Button({ type: ButtonType.Circle }) {
            AppIcon(Icon.Close, 20, $r('app.color.wb_ink'))
          }.width(44).height(44).backgroundColor(Color.Transparent).enabled(!this.saving)
            .accessibilityText(this.reviewed ? '返回修改' : '关闭编辑').onClick(() => this.closeEditor())
        }.width('100%')
        this.identity()
        Text(this.nodeName).fontSize(13).lineHeight(21).fontColor($r('app.color.wb_sub'))
        if (this.loading) {
          Text('正在读取 DHCP 配置…').fontSize(13).fontColor($r('app.color.wb_sub'))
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
