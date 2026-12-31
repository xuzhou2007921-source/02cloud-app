package com.portal02.cloud

import android.net.DnsResolver
import android.net.Network
import android.os.Build
import io.nekohasekai.libbox.ExchangeContext
import io.nekohasekai.libbox.LocalDNSTransport
import java.net.Inet4Address
import java.net.Inet6Address
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference

/**
 * Platform local-DNS transport for the sing-box core.
 *
 * Without this, the core's `local` DNS server falls back to reading
 * /etc/resolv.conf (absent on Android) and dialing 127.0.0.1:53 itself,
 * so local resolution dies together with any default-interface mistake.
 * Here queries go through Android's resolver explicitly bound to the
 * underlying (non-VPN) network supplied by [networkProvider], so they
 * never enter the tunnel. DnsResolver exposes no socket fd to protect();
 * binding the query to the underlying network is the equivalent
 * protection, and our own package is additionally excluded from the
 * tunnel in openTun.
 *
 * API 29+ uses raw wire-format queries (all record types, real TTLs and
 * rcodes). Older versions use typed A/AAAA lookups on the underlying
 * network, which is all the platform offers there.
 */
class LocalDnsTransport(
    private val networkProvider: () -> Network?
) : LocalDNSTransport {

    override fun raw(): Boolean = Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q

    override fun exchange(ctx: ExchangeContext, message: ByteArray) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
            throw Exception("raw local DNS not supported on this Android version")
        }
        val network = networkProvider()
            ?: throw Exception("no underlying network for local DNS")
        val latch = CountDownLatch(1)
        val failure = AtomicReference<Exception?>(null)
        // 308: after a timeout the late callback must not touch
        // the exchange context the core may already have freed.
        val completed = AtomicBoolean(false)
        DnsResolver.getInstance().rawQuery(
            network,
            message,
            DnsResolver.FLAG_EMPTY,
            { it.run() },
            null,
            object : DnsResolver.Callback<ByteArray> {
                override fun onAnswer(answer: ByteArray, rcode: Int) {
                    if (!completed.compareAndSet(false, true)) return
                    try {
                        ctx.rawSuccess(answer)
                    } finally {
                        latch.countDown()
                    }
                }

                override fun onError(error: DnsResolver.DnsException) {
                    if (!completed.compareAndSet(false, true)) return
                    failure.set(
                        Exception("local DNS query failed (code ${error.code})")
                    )
                    latch.countDown()
                }
            }
        )
        if (!latch.await(QUERY_TIMEOUT_SECONDS, TimeUnit.SECONDS)) {
            completed.set(true)
            throw Exception("local DNS query timed out")
        }
        failure.get()?.let { throw it }
    }

    override fun lookup(ctx: ExchangeContext, network: String, domain: String) {
        val underlying = networkProvider()
            ?: throw Exception("no underlying network for local DNS")
        val wantV6 = network.contains("6")
        val host = domain.removeSuffix(".")
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val latch = CountDownLatch(1)
            val failure = AtomicReference<Exception?>(null)
            val completed = AtomicBoolean(false)
            DnsResolver.getInstance().query(
                underlying,
                host,
                if (wantV6) DnsResolver.TYPE_AAAA else DnsResolver.TYPE_A,
                DnsResolver.FLAG_EMPTY,
                { it.run() },
                null,
                object : DnsResolver.Callback<List<java.net.InetAddress>> {
                    override fun onAnswer(
                        answer: List<java.net.InetAddress>,
                        rcode: Int
                    ) {
                        if (!completed.compareAndSet(false, true)) return
                        try {
                            for (addr in answer) {
                                val text = addr.hostAddress ?: continue
                                ctx.success(text.substringBefore('%'))
                            }
                        } finally {
                            latch.countDown()
                        }
                    }

                    override fun onError(error: DnsResolver.DnsException) {
                        if (!completed.compareAndSet(false, true)) return
                        failure.set(
                            Exception("local DNS lookup failed (code ${error.code})")
                        )
                        latch.countDown()
                    }
                }
            )
            if (!latch.await(QUERY_TIMEOUT_SECONDS, TimeUnit.SECONDS)) {
                completed.set(true)
                throw Exception("local DNS lookup timed out")
            }
            failure.get()?.let { throw it }
        } else {
            val addresses = underlying.getAllByName(host)
            var sent = 0
            for (addr in addresses) {
                val matches = if (wantV6) addr is Inet6Address else addr is Inet4Address
                if (!matches) continue
                val text = addr.hostAddress ?: continue
                ctx.success(text.substringBefore('%'))
                sent++
            }
            if (sent == 0) {
                throw Exception("local DNS lookup returned no usable address")
            }
        }
    }

    private companion object {
        const val QUERY_TIMEOUT_SECONDS = 8L
    }
}
