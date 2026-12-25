import { ServiceEndpoint } from '../model/Types'

// Subset of @tabler/icons-webfont 3.34.1 (outline), using the original code points.
export const ICON_FONT = 'WrtMateIcons'

export enum Icon {
  ArrowDown = '\uea16',
  Back = '\uea19',
  ArrowRight = '\uea1f',
  ArrowUp = '\uea25',
  Minimize = '\uea29',
  Check = '\uea5e',
  ChevronDown = '\uea5f',
  ChevronLeft = '\uea60',
  ChevronRight = '\uea61',
  More = '\uea95',
  Edit = '\uea98',
  Logs = '\ueaa2',
  Home = '\ueac1',
  Plus = '\ueb0b',
  Refresh = '\ueb13',
  Route = '\ueb17',
  Router = '\ueb18',
  Search = '\ueb1c',
  Send = '\ueb1e',
  Ram = '\ueb1f',
  Settings = '\ueb20',
  Shield = '\ueb22',
  World = '\ueb54',
  Close = '\ueb55',
  Devices = '\ueb87',
  Terminal = '\uebef',
  Pulse = '\ued23',
  Pause = '\ued45',
  Play = '\ued46',
  Cpu = '\uef8e',
  Broken = '\uf402',
  CloudNetwork = '\ufc78'
}

export function serviceIcon(service: ServiceEndpoint): Icon {
  switch (service.builtinType || service.iconKey) {
    case 'luci': return Icon.Router
    case 'mihomo': return Icon.Route
    case 'lucky': return Icon.CloudNetwork
    default: return Icon.World
  }
}

@Builder
export function AppIcon(glyph: string, size: number, color: ResourceColor) {
  Text(glyph).fontFamily(ICON_FONT).fontSize(`${size}vp`).fontColor(color)
    .textAlign(TextAlign.Center).accessibilityLevel('no')
}
