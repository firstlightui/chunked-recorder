package com.nativephp.mobile.bridge

interface BridgeFunction {
    fun execute(parameters: Map<String, Any>): Map<String, Any>
}

object BridgeResponse {
    fun success(data: Map<String, Any>) = data
    fun error(code: String, message: String) = mapOf("status" to "error", "code" to code, "message" to message)
}
