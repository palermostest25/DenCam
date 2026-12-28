package app.dencam.camera.net

import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import app.dencam.camera.core.Protocol
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.Signature
import java.security.spec.ECGenParameterSpec
import java.util.Base64

/** The phone's enrolment key. It is generated in Android Keystore and cannot be exported. */
object Identity {
    private const val ALIAS = "dencam-device"
    private val store by lazy { KeyStore.getInstance("AndroidKeyStore").apply { load(null) } }

    private val spki: ByteArray by lazy {
        if (!store.containsAlias(ALIAS)) {
            KeyPairGenerator.getInstance(KeyProperties.KEY_ALGORITHM_EC, "AndroidKeyStore").apply {
                initialize(KeyGenParameterSpec.Builder(ALIAS, KeyProperties.PURPOSE_SIGN)
                    .setAlgorithmParameterSpec(ECGenParameterSpec("secp256r1")).setDigests(KeyProperties.DIGEST_SHA256).build())
            }.generateKeyPair()
        }
        store.getCertificate(ALIAS).publicKey.encoded
    }
    val deviceId: String by lazy { Protocol.deviceId(spki) }
    val publicKey: String by lazy { Base64.getEncoder().encodeToString(spki) }

    fun sign(payload: ByteArray): String = Signature.getInstance("SHA256withECDSA").run {
        publicKey // make sure the key exists
        initSign(store.getKey(ALIAS, null) as java.security.PrivateKey)
        update(payload)
        Base64.getEncoder().encodeToString(sign())
    }
}
