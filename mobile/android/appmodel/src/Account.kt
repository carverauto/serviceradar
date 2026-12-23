package com.serviceradar.mobile.appmodel

import com.serviceradar.mobile.core.Bootstrap
import kotlinx.serialization.json.JsonPrimitive

/** The signed-in user. [name] is the email address when the user has no display name. */
data class Account(val name: String, val email: String) {
    companion object {
        fun of(bootstrap: Bootstrap): Account {
            fun text(name: String) = (bootstrap.user[name] as? JsonPrimitive)?.takeIf { it.isString }?.content.orEmpty()
            val email = text("email")
            return Account(text("display_name").ifBlank { email }, email)
        }
    }
}
