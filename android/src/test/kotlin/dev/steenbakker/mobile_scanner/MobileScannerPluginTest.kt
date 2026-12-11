package dev.steenbakker.mobile_scanner

import android.app.Activity
import android.os.Looper
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.StandardMethodCodec
import io.flutter.view.TextureRegistry
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Test
import org.junit.runner.RunWith
import org.mockito.Mockito
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import java.nio.ByteBuffer

/**
 * Regression tests for the [BarcodeHandler] event stream lifecycle in
 * [MobileScannerPlugin], including activity detach/reattach (#1537).
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
internal class MobileScannerPluginTest {

    private companion object {
        const val EVENT_CHANNEL = "dev.steenbakker.mobile_scanner/scanner/event"
    }

    private class FakeBinaryMessenger : BinaryMessenger {
        val handlers = mutableMapOf<String, BinaryMessenger.BinaryMessageHandler?>()
        val handlerRegistrations =
            mutableMapOf<String, MutableList<BinaryMessenger.BinaryMessageHandler?>>()
        val sentEvents = mutableListOf<Pair<String, Any?>>()

        override fun send(channel: String, message: ByteBuffer?) {
            send(channel, message, null)
        }

        override fun send(
            channel: String,
            message: ByteBuffer?,
            callback: BinaryMessenger.BinaryReply?,
        ) {
            val decoded = message?.let {
                it.rewind()
                StandardMethodCodec.INSTANCE.decodeEnvelope(it)
            }
            sentEvents.add(channel to decoded)
            callback?.reply(null)
        }

        override fun setMessageHandler(
            channel: String,
            handler: BinaryMessenger.BinaryMessageHandler?,
        ) {
            handlers[channel] = handler
            handlerRegistrations.getOrPut(channel) { mutableListOf() }.add(handler)
        }

        fun invokeEventChannelMethod(method: String) {
            val handler = requireNotNull(handlers[EVENT_CHANNEL]) {
                "No stream handler registered on $EVENT_CHANNEL"
            }
            val encoded = StandardMethodCodec.INSTANCE.encodeMethodCall(MethodCall(method, null))
            encoded.rewind()
            handler.onMessage(encoded) { }
        }
    }

    private fun createFlutterBinding(
        messenger: BinaryMessenger,
    ): FlutterPlugin.FlutterPluginBinding {
        val binding = Mockito.mock(FlutterPlugin.FlutterPluginBinding::class.java)
        Mockito.`when`(binding.binaryMessenger).thenReturn(messenger)
        Mockito.`when`(binding.textureRegistry)
            .thenReturn(Mockito.mock(TextureRegistry::class.java))
        return binding
    }

    private fun createActivityBinding(): ActivityPluginBinding {
        val binding = Mockito.mock(ActivityPluginBinding::class.java)
        Mockito.`when`(binding.activity).thenReturn(Mockito.mock(Activity::class.java))
        return binding
    }

    @Test
    fun barcodeHandler_survivesActivityRecreation_andDeliversEventsWithoutRelisten() {
        val messenger = FakeBinaryMessenger()
        val flutterBinding = createFlutterBinding(messenger)
        val plugin = MobileScannerPlugin()

        plugin.onAttachedToEngine(flutterBinding)
        val initialHandler = plugin.barcodeHandler
        assertNotNull(initialHandler)

        val firstActivityBinding = createActivityBinding()
        plugin.onAttachedToActivity(firstActivityBinding)

        // Dart subscribes once on the cached broadcast stream.
        messenger.invokeEventChannelMethod("listen")

        val beforeRecreateEvent = mapOf("name" to "barcode", "data" to emptyList<Any>())
        plugin.barcodeHandler!!.publishEvent(beforeRecreateEvent)
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(1, messenger.sentEvents.size)

        // Activity detaches and a new activity attaches while the Dart
        // subscription is still alive (so Dart does not send a new "listen").
        plugin.onDetachedFromActivity()
        val secondActivityBinding = createActivityBinding()
        plugin.onAttachedToActivity(secondActivityBinding)

        // The same engine-scoped BarcodeHandler (and its sink) must survive.
        assertSame(initialHandler, plugin.barcodeHandler)
        assertEquals(1, messenger.handlerRegistrations[EVENT_CHANNEL]?.size)

        val afterRecreateEvent = mapOf("name" to "barcode", "data" to listOf("after-reattach"))
        plugin.barcodeHandler!!.publishEvent(afterRecreateEvent)
        shadowOf(Looper.getMainLooper()).idle()

        assertEquals(2, messenger.sentEvents.size)
        assertEquals(EVENT_CHANNEL, messenger.sentEvents[1].first)
        assertEquals(afterRecreateEvent, messenger.sentEvents[1].second)
    }

    @Test
    fun barcodeHandler_survivesConfigChangeReattach_andDeliversEvents() {
        val messenger = FakeBinaryMessenger()
        val flutterBinding = createFlutterBinding(messenger)
        val plugin = MobileScannerPlugin()

        plugin.onAttachedToEngine(flutterBinding)
        plugin.onAttachedToActivity(createActivityBinding())
        messenger.invokeEventChannelMethod("listen")

        plugin.onDetachedFromActivityForConfigChanges()
        plugin.onReattachedToActivityForConfigChanges(createActivityBinding())

        val event = mapOf("name" to "barcode", "data" to listOf("after-config-change"))
        plugin.barcodeHandler!!.publishEvent(event)
        shadowOf(Looper.getMainLooper()).idle()

        assertEquals(1, messenger.sentEvents.size)
        assertEquals(event, messenger.sentEvents.single().second)
    }

    @Test
    fun barcodeHandler_disposesOnEngineDetach_andHandlesCancelAndRelisten() {
        val messenger = FakeBinaryMessenger()
        val flutterBinding = createFlutterBinding(messenger)
        val plugin = MobileScannerPlugin()

        plugin.onAttachedToEngine(flutterBinding)
        val handler = requireNotNull(plugin.barcodeHandler)
        plugin.onAttachedToActivity(createActivityBinding())

        messenger.invokeEventChannelMethod("listen")
        messenger.invokeEventChannelMethod("cancel")

        handler.publishEvent(mapOf("name" to "barcode", "data" to listOf("dropped")))
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(0, messenger.sentEvents.size)

        // Re-listening after full cancellation attaches a fresh sink.
        messenger.invokeEventChannelMethod("listen")
        val resumedEvent = mapOf("name" to "barcode", "data" to listOf("resumed"))
        handler.publishEvent(resumedEvent)
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(1, messenger.sentEvents.size)
        assertEquals(resumedEvent, messenger.sentEvents.single().second)

        // Detaching from the engine clears the stream handler and sink.
        plugin.onDetachedFromActivity()
        plugin.onDetachedFromEngine(flutterBinding)

        assertNull(plugin.barcodeHandler)
        assertNull(messenger.handlers[EVENT_CHANNEL])

        handler.publishEvent(mapOf("name" to "barcode", "data" to listOf("after-detach")))
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(1, messenger.sentEvents.size)
    }
}
