export const godViewLifecycleBootstrapEventLayerMethods = {
  registerLayerEvents() {
    this.state.handleEvent("god_view:set_layers", ({layers}) => {
      if (layers && typeof layers === "object") {
        this.state.layers = {
          mantle: layers.mantle !== false,
          crust: layers.crust !== false,
          atmosphere: Boolean(this.state.packetFlowEnabled) && layers.atmosphere !== false,
          security: layers.security !== false,
        }
        if (this.state.lastGraph) this.deps.renderGraph(this.state.lastGraph)
      }
    })

    this.state.handleEvent("god_view:set_topology_layers", ({layers}) => {
      if (layers && typeof layers === "object") {
        const prev = this.state.topologyLayers || {}
        const nextHorizonEgress =
          typeof layers.horizon_egress === "boolean"
            ? layers.horizon_egress
            : prev.horizon_egress === true
        this.state.topologyLayers = {
          backbone: typeof layers.backbone === "boolean" ? layers.backbone : prev.backbone !== false,
          inferred: typeof layers.inferred === "boolean" ? layers.inferred : prev.inferred !== false,
          last_known: typeof layers.last_known === "boolean" ? layers.last_known : prev.last_known === true,
          endpoints: typeof layers.endpoints === "boolean" ? layers.endpoints : prev.endpoints !== false,
          mtr_paths:
            typeof layers.mtr_paths === "boolean" ? layers.mtr_paths : prev.mtr_paths !== false,
          horizon_egress: nextHorizonEgress,
        }
        if (!nextHorizonEgress) {
          this.state.selectedHorizonEntity = null
          this.state.hoveredHorizonKey = null
        }
        // Turning the endpoints layer off hides attachment geometry; it does not discard which
        // clusters the operator opened. Keep expansion state across partial layer updates.
        if (this.state.lastGraph) this.deps.renderGraph(this.state.lastGraph)
      }
    })

    this.state.handleEvent("god_view:mtr_path_data", ({paths}) => {
      this.state.mtrPathData = Array.isArray(paths) ? paths : []
      if (this.state.lastGraph) this.deps.renderGraph(this.state.lastGraph)
    })

    this.state.handleEvent("god_view:horizon_egress_data", (payload) => {
      this.state.horizonEgressData = payload && typeof payload === "object" ? payload : null
      if (this.state.lastGraph) this.deps.renderGraph(this.state.lastGraph)
    })
  },
}
