package com.serviceradar.mobile.dashboards

import com.serviceradar.mobile.dashboards.view.choiceLabel
import com.serviceradar.mobile.dashboards.view.choices
import org.junit.Assert.assertEquals
import org.junit.Test

class ChoicesTest {
    private fun variable(type: VariableType, options: List<String>, default: String) =
        DashboardVariable("region", "Region", type, options, default)

    @Test
    fun theUserCanGoBackToAnEmptyDefault() {
        val choices = variable(VariableType.STRING, listOf("east", "west"), "").choices
        assertEquals(listOf("All", "east", "west"), choices.map(::choiceLabel))
        assertEquals("", choices.first())
        assertEquals(listOf("east"), variable(VariableType.STRING, listOf("east"), "east").choices)
    }

    @Test
    fun onlyATruthValueHasChoicesWithoutOptions() {
        assertEquals(listOf("true", "false"), variable(VariableType.BOOLEAN, emptyList(), "true").choices)
        assertEquals(emptyList<String>(), variable(VariableType.STRING, emptyList(), "").choices)
    }

    @Test
    fun aTruthValueWithAnEmptyDefaultCanGoBackToAll() {
        val choices = variable(VariableType.BOOLEAN, emptyList(), "").choices
        assertEquals(listOf("All", "true", "false"), choices.map(::choiceLabel))
    }
}
