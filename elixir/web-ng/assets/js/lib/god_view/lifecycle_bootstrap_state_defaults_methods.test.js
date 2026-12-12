import {describe, expect, it} from "vitest"

import {bindApi, createStateBackedContext} from "./api_helpers"
import {godViewLifecycleBootstrapStateDefaultsMethods} from "./lifecycle_bootstrap_state_defaults_methods"

describe("lifecycle_bootstrap_state_defaults_methods", () => {
  it("initLifecycleState shows current attachments and leaves historical links off", () => {
    const state = {}
    const ctx = createStateBackedContext(state, {})
    Object.assign(ctx, bindApi(ctx, godViewLifecycleBootstrapStateDefaultsMethods))

    ctx.initLifecycleState()

    expect(state.topologyLayers).toEqual({
      backbone: true,
      inferred: true,
      last_known: false,
      endpoints: true,
      mtr_paths: true,
      horizon_egress: false,
    })
    expect(state.horizonEgressData).toBeNull()
    expect(state.selectedHorizonEntity).toBeNull()
    expect(state.managedTopologyCameraBaseMinZoom).toEqual(-2)
    expect(state.managedTopologySceneMinZoom).toBeNull()
    expect(state.managedTopologySceneMinZoomKey).toBeNull()
    expect(state.managedTopologySceneForMinZoom).toBeNull()
    expect(state.managedTopologyCameraErrorActive).toBe(false)
    expect(state.managedTopologyCameraErrorPreviousSummary).toBeNull()
  })
})
