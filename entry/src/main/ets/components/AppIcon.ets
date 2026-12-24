import { ServiceEndpoint } from '../model/Types'

// Subset of @tabler/icons-webfont 3.34.1 (outline), using the original code points.
export const ICON_FONT = 'WrtMateIcons'

export enum Icon {
  Back = '\uea19',
  ArrowRight = '\uea1f',
  Minimize = '\uea29',
  Check = '\uea5e',
  ChevronDown = '\uea5f',
  ChevronLeft = '\uea60',
  ChevronRight = '\uea61',
  More = '\uea95',
  Edit = '\uea98',
  Home = '\ueac1',
  Plus = '\ueb0b',
  Refresh = '\ueb13',
  Route = '\ueb17',
  Router = '\ueb18',
  Settings = '\ueb20',
  World = '\ueb54',
  Close = '\ueb55',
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
