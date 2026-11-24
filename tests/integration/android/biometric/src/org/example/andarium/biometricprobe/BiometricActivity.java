// SPDX-License-Identifier: Apache-2.0
package org.example.andarium.biometricprobe;

import android.app.Activity;
import android.app.KeyguardManager;
import android.hardware.biometrics.BiometricManager;
import android.hardware.biometrics.BiometricPrompt;
import android.os.Bundle;
import android.os.CancellationSignal;
import android.security.keystore.KeyGenParameterSpec;
import android.security.keystore.KeyPermanentlyInvalidatedException;
import android.security.keystore.KeyProperties;
import android.util.Log;
import android.widget.TextView;

import java.security.KeyStore;

import javax.crypto.Cipher;
import javax.crypto.KeyGenerator;
import javax.crypto.SecretKey;

/**
 * Authenticates once per start through BiometricPrompt with an AES key that needs strong
 * biometrics for every use and is invalidated by a new enrollment, and encrypts with it: only an
 * auth token whose MAC KeyMint accepts lets the encryption run. Every outcome is one log line,
 * tag AndariumBiometricProbe, "result=<outcome>".
 *
 * Extras: "mode" "status" reports BiometricManager's answers for strong biometrics, alone and
 * with the screen lock, and whether the device is secure; "mode" "reset" deletes the key first,
 * so a new one binds to the authenticator ID that holds now; "mode" "credential" uses a key that
 * strong biometrics or the screen lock authorize, which binds to the user's secure ID, and lets
 * the prompt offer both.
 */
public final class BiometricActivity extends Activity {
    private static final String TAG = "AndariumBiometricProbe";
    private static final String KEY = "andarium-biometric-probe";
    private static final String CREDENTIAL_KEY = "andarium-biometric-probe-credential";
    private static final int STRONG = BiometricManager.Authenticators.BIOMETRIC_STRONG;
    private static final int CREDENTIAL = BiometricManager.Authenticators.DEVICE_CREDENTIAL;

    private TextView mText;
    private CancellationSignal mCancel;

    @Override
    protected void onCreate(Bundle state) {
        super.onCreate(state);
        mText = new TextView(this);
        mText.setTextSize(20);
        mText.setPadding(48, 160, 48, 48);
        setContentView(mText);
    }

    @Override
    protected void onResume() {
        super.onResume();
        if (mCancel != null) return;
        final String mode = getIntent().getStringExtra("mode");
        final boolean credential = "credential".equals(mode);
        final BiometricManager biometrics = getSystemService(BiometricManager.class);
        final int status = biometrics.canAuthenticate(STRONG);
        if ("status".equals(mode)) {
            report("status " + status + " with-credential "
                    + biometrics.canAuthenticate(STRONG | CREDENTIAL) + " secure "
                    + getSystemService(KeyguardManager.class).isDeviceSecure());
            return;
        }
        if (status != BiometricManager.BIOMETRIC_SUCCESS) {
            report("status " + status);
            return;
        }
        final String alias = credential ? CREDENTIAL_KEY : KEY;
        final Cipher cipher;
        try {
            final KeyStore store = KeyStore.getInstance("AndroidKeyStore");
            store.load(null);
            if ("reset".equals(mode)) store.deleteEntry(alias);
            if (!store.containsAlias(alias)) {
                final KeyGenerator generator = KeyGenerator.getInstance(
                        KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore");
                generator.init(new KeyGenParameterSpec.Builder(alias,
                        KeyProperties.PURPOSE_ENCRYPT | KeyProperties.PURPOSE_DECRYPT)
                        .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                        .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                        .setUserAuthenticationRequired(true)
                        .setUserAuthenticationParameters(0, credential
                                ? KeyProperties.AUTH_BIOMETRIC_STRONG
                                        | KeyProperties.AUTH_DEVICE_CREDENTIAL
                                : KeyProperties.AUTH_BIOMETRIC_STRONG)
                        .build());
                generator.generateKey();
            }
            cipher = Cipher.getInstance("AES/GCM/NoPadding");
            cipher.init(Cipher.ENCRYPT_MODE, (SecretKey) store.getKey(alias, null));
        } catch (KeyPermanentlyInvalidatedException e) {
            report("invalidated");
            return;
        } catch (Exception e) {
            report("key-failed " + e);
            return;
        }
        mCancel = new CancellationSignal();
        final BiometricPrompt.Builder prompt = new BiometricPrompt.Builder(this)
                .setTitle("Biometric probe");
        if (credential) {
            // A prompt that offers the screen lock has no negative button.
            prompt.setAllowedAuthenticators(STRONG | CREDENTIAL);
        } else {
            prompt.setAllowedAuthenticators(STRONG)
                    .setNegativeButton("Cancel", getMainExecutor(),
                            (dialog, which) -> report("negative"));
        }
        prompt.build()
                .authenticate(new BiometricPrompt.CryptoObject(cipher), mCancel, getMainExecutor(),
                        new BiometricPrompt.AuthenticationCallback() {
                            @Override
                            public void onAuthenticationSucceeded(
                                    BiometricPrompt.AuthenticationResult result) {
                                try {
                                    final byte[] sealed = result.getCryptoObject().getCipher()
                                            .doFinal("probe".getBytes());
                                    report("encrypted " + sealed.length);
                                } catch (Exception e) {
                                    report("cipher-failed " + e);
                                }
                            }

                            @Override
                            public void onAuthenticationError(int code, CharSequence message) {
                                report("error " + code + " " + message);
                            }

                            @Override
                            public void onAuthenticationFailed() {
                                Log.i(TAG, "attempt not recognized");
                            }
                        });
    }

    private void report(String outcome) {
        Log.i(TAG, "result=" + outcome);
        mText.setText(outcome);
    }
}
