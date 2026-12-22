package com.serviceradar.mobile.core.map

/** A style layer that does something when the user taps it: a cluster opens up, a row shows its details. */
data class TapTarget(val source: MapLayerRows, val styleLayerId: String, val isCluster: Boolean)

/** What a tap can hit, the uppermost first. A layer without details, such as names over sites, is no obstacle. */
val MapDrawing.tapTargets: List<TapTarget>
    get() = layers.asReversed().map { it.source }.flatMap { source ->
        listOfNotNull(
            source.layer.clusterLayerId?.let { TapTarget(source, it, isCluster = true) },
            TapTarget(source, source.layer.id, isCluster = false).takeIf { source.layer.sheet != null },
        )
    }
