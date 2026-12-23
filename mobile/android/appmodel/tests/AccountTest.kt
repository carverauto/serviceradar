package com.serviceradar.mobile.appmodel

import com.serviceradar.mobile.core.Bootstrap
import org.junit.Assert.assertEquals
import org.junit.Test

class AccountTest {
    @Test
    fun aUserWithoutANameIsShownByEmail() {
        fun account(user: String): Account {
            val document = """{"api_level":1,"user":$user,"permissions":[],"features":[],"home_dashboard":null}"""
            return Account.of(Bootstrap.decode(document.toByteArray()))
        }
        val email = "operator@example.com"
        assertEquals(
            Account("Example Operator", email),
            account("""{"display_name":"Example Operator","email":"$email"}"""),
        )
        assertEquals(Account(email, email), account("""{"display_name":null,"email":"$email"}"""))
    }
}
