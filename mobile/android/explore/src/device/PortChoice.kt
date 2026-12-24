package com.serviceradar.mobile.explore.device

/** Which ports the page with all of them has, in the order of the control. [filter] asks the server for them. */
enum class PortChoice(val title: String, internal val filter: String) {
    /** Every port with a link, also one with errors. */
    UP("Up", " if_oper_status:1"),

    /** Every other one, also one that nobody uses. The server leaves out those that never reported a state. */
    DOWN("Down", " !if_oper_status:1"),
    ALL("All", ""),
    ;

    internal fun has(port: Port): Boolean = when (this) {
        UP -> port.state.isUp
        DOWN -> !port.state.isUp
        ALL -> true
    }
}
