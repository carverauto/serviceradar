import AllMetadataCard from "./AllMetadataCard"
import BulkEditTagsToggle from "./BulkEditTagsToggle"
import CameraGridViewport from "./CameraGridViewport"
import CameraPtzPad from "./CameraPtzPad"
import CameraRelayStatusStream from "./CameraRelayStatusStream"
import CameraStill from "./CameraStill"
import CameraVerticalTimeline from "./CameraVerticalTimeline"
import CommandPalette from "./CommandPalette"
import CredentialDeepLinkFocus from "./CredentialDeepLinkFocus"
import ValueBrowser from "./ValueBrowser"
import DialogTopLayer from "./DialogTopLayer"
import ToastTopLayer from "./ToastTopLayer"
import TimezoneSelect from "./TimezoneSelect"
import DashboardPanels from "./DashboardPanels"
import DashboardMapViewSelect from "./DashboardMapViewSelect"
import DashboardWindowSelect from "./DashboardWindowSelect"
import DetailsState from "./DetailsState"
import FullscreenToggle from "./FullscreenToggle"
import UserTime from "./UserTime"
import ServerAddressCode from "./ServerAddressCode"
import SettingsNavTree from "./SettingsNavTree"
import ServicePickerKeys from "./ServicePickerKeys"
import SettingsViewFilter from "./SettingsViewFilter"
import SRQLInput from "./SRQLInput"
import SRQLTimeCookie from "./SRQLTimeCookie"
import NetflowTrafficTooltip from "./charts/NetflowTrafficTooltip"
import GodViewControlsState from "./god_view/GodViewControlsState"
import GodViewFullscreen from "./god_view/GodViewFullscreen"
import TimeseriesChart from "./charts/TimeseriesChart"
import TimeseriesCombinedChart from "./charts/TimeseriesCombinedChart"
import FlowSparkline from "./charts/FlowSparkline"
import FlowRateChart from "./charts/FlowRateChart"
import FlowDonut from "./charts/FlowDonut"
import BandwidthGauge from "./charts/BandwidthGauge"
import ChartRangeSelection from "./charts/ChartRangeSelection"
import {lazyHook} from "./lazy_hook"

const terminalLibraries = () => [
  import("@xterm/xterm"),
  import("@xterm/addon-fit"),
  import("@xterm/addon-clipboard"),
]

// Hooks that pull in large libraries (React, d3, Mapbox, hls.js, deck.gl,
// Monaco) load on demand; //elixir/web-ng/assets:app_js_budget_test holds the
// size of everything imported above. The hooks on /cameras stay static so live
// video never waits for a second download.
const Passkeys = lazyHook(() => import("./Passkeys"))
const CameraArchivePlayer = lazyHook(() => import("./CameraArchivePlayer"))
const CameraTimelinePlayer = lazyHook(() => import("./CameraTimelinePlayer"))
const DashboardBuilderCanvas = lazyHook(() => import("./DashboardBuilderCanvas"), {events: ["clear_canvas_draft"]})
const DashboardPanelChart = lazyHook(() => import("./DashboardPanelChart"))
const DashboardWasmHost = lazyHook(() => import("./DashboardWasmHost"), {
  libraries: () => [
    import("mapbox-gl"),
    import("@deck.gl/core"),
    import("@deck.gl/layers"),
    import("@deck.gl/geo-layers"),
    import("@deck.gl/mapbox"),
    import("apache-arrow"),
  ],
})
const DeclarativeCheckCanvasHook = lazyHook(() => import("./DeclarativeCheckCanvasHook"), {
  events: ["test_run_result", "download_canonical_json"],
})
const JdmEditorHook = lazyHook(() => import("./JdmEditorHook"), {events: ["jdm_editor_update"]})
const MapboxFlowMap = lazyHook(() => import("./MapboxFlowMap"))
const MapboxLocationPicker = lazyHook(() => import("./MapboxLocationPicker"), {
  events: ["set_location_picker_point"],
})
const OperationsTrafficMap = lazyHook(() => import("./OperationsTrafficMap"))
const ProxmoxConsoleTerminal = lazyHook(() => import("./ProxmoxConsoleTerminal"), {libraries: terminalLibraries})
const RemoteAccessDesktopSession = lazyHook(() => import("./RemoteAccessDesktopSession"))
const RemoteAccessApplication = lazyHook(() => import("./RemoteAccessApplication"))
const RemoteAccessSSHConsole = lazyHook(() => import("./RemoteAccessSSHConsole"), {libraries: terminalLibraries})
const RemoteAccessTCPText = lazyHook(() => import("./RemoteAccessTCPText"))
const RemoteAccessTerminal = lazyHook(() => import("./RemoteAccessTerminal"), {libraries: terminalLibraries})
const RemoteConsoleTerminal = lazyHook(() => import("./RemoteConsoleTerminal"), {libraries: terminalLibraries})
const SRQLEditor = lazyHook(() => import("./SRQLEditor"), {
  libraries: () => [import("monaco-editor/esm/vs/editor/editor.api")],
})
const SpatialSurveyMap = lazyHook(() => import("./SpatialSurveyMap"), {
  libraries: () => [import("@deck.gl/core"), import("@deck.gl/layers")],
})
const NetflowSankeyChart = lazyHook(() => import("./charts/NetflowSankeyChart"))
const NetflowStackedAreaChart = lazyHook(() => import("./charts/NetflowStackedAreaChart"))
const NetflowStacked100Chart = lazyHook(() => import("./charts/NetflowStacked100Chart"))
const NetflowLineSeriesChart = lazyHook(() => import("./charts/NetflowLineSeriesChart"))
const NetflowGridChart = lazyHook(() => import("./charts/NetflowGridChart"))
const NetflowTalkersIcicle = lazyHook(() => import("./charts/NetflowTalkersIcicle"))
const BGPTimeSeriesChart = lazyHook(() => import("./charts/BGPTimeSeriesChart"))
const GodViewBinaryStream = lazyHook(() => import("./god_view/GodViewBinaryStream"), {
  events: [
    "god_view:reset_view",
    "god_view:set_layers",
    "god_view:set_bitmap_query",
    "god_view:set_filters",
    "god_view:set_topology_layers",
    "god_view:mtr_path_data",
    "god_view:horizon_egress_data",
    "god_view:set_zoom_mode",
  ],
})

export default {
  Passkeys,
  AllMetadataCard,
  BulkEditTagsToggle,
  CameraArchivePlayer,
  CameraGridViewport,
  CameraPtzPad,
  CameraRelayStatusStream,
  CameraStill,
  CameraTimelinePlayer,
  CameraVerticalTimeline,
  CommandPalette,
  CredentialDeepLinkFocus,
  DialogTopLayer,
  ValueBrowser,
  ToastTopLayer,
  TimezoneSelect,
  DashboardBuilderCanvas,
  DashboardPanelChart,
  DashboardPanels,
  DashboardMapViewSelect,
  DashboardWindowSelect,
  DashboardWasmHost,
  DeclarativeCheckCanvasHook,
  DetailsState,
  FullscreenToggle,
  JdmEditorHook,
  UserTime,
  MapboxFlowMap,
  MapboxLocationPicker,
  OperationsTrafficMap,
  ProxmoxConsoleTerminal,
  RemoteAccessDesktopSession,
  RemoteAccessApplication,
  RemoteAccessSSHConsole,
  RemoteAccessTCPText,
  RemoteAccessTerminal,
  RemoteConsoleTerminal,
  ServerAddressCode,
  SettingsNavTree,
  ServicePickerKeys,
  SettingsViewFilter,
  SRQLEditor,
  SRQLInput,
  SRQLTimeCookie,
  SpatialSurveyMap,
  NetflowSankeyChart,
  NetflowStackedAreaChart,
  NetflowStacked100Chart,
  NetflowLineSeriesChart,
  NetflowGridChart,
  NetflowTrafficTooltip,
  NetflowTalkersIcicle,
  BGPTimeSeriesChart,
  GodViewBinaryStream,
  GodViewControlsState,
  GodViewFullscreen,
  TimeseriesChart,
  TimeseriesCombinedChart,
  FlowSparkline,
  FlowRateChart,
  FlowDonut,
  BandwidthGauge,
  ChartRangeSelection,
}
