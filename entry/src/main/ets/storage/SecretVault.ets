import { huks } from '@kit.UniversalKeystoreKit';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN: number = 0x2026;
const TAG: string = 'SecretVault';

const KEY_ALIAS: string = 'wglink_secret_aes256_v1';
const NONCE_LEN: number = 12;
const TAG_LEN: number = 16;
const AAD_BYTES: Uint8Array = new Uint8Array([0x57, 0x47, 0x4c, 0x49, 0x4e, 0x4b, 0x56, 0x31]); // 'WGLINKV1'
const SECRETS_DIR: string = 'secrets';
const FILE_MAGIC: number = 0x57; // 'W'
const FILE_VERSION: number = 0x01;

function zeroBytes(buf: Uint8Array): void {
  buf.fill(0);
}

function makeKeyGenOptions(): huks.HuksOptions {
  return {
    properties: [
      { tag: huks.HuksTag.HUKS_TAG_ALGORITHM, value: huks.HuksKeyAlg.HUKS_ALG_AES },
      { tag: huks.HuksTag.HUKS_TAG_KEY_SIZE, value: huks.HuksKeySize.HUKS_AES_KEY_SIZE_256 },
      {
        tag: huks.HuksTag.HUKS_TAG_PURPOSE,
        value: huks.HuksKeyPurpose.HUKS_KEY_PURPOSE_ENCRYPT | huks.HuksKeyPurpose.HUKS_KEY_PURPOSE_DECRYPT,
      },
      { tag: huks.HuksTag.HUKS_TAG_PADDING, value: huks.HuksKeyPadding.HUKS_PADDING_NONE },
      { tag: huks.HuksTag.HUKS_TAG_BLOCK_MODE, value: huks.HuksCipherMode.HUKS_MODE_GCM },
    ],
  };
}

function makeEncryptOptions(nonce: Uint8Array, inData?: Uint8Array): huks.HuksOptions {
  return {
    properties: [
      { tag: huks.HuksTag.HUKS_TAG_ALGORITHM, value: huks.HuksKeyAlg.HUKS_ALG_AES },
      { tag: huks.HuksTag.HUKS_TAG_KEY_SIZE, value: huks.HuksKeySize.HUKS_AES_KEY_SIZE_256 },
      { tag: huks.HuksTag.HUKS_TAG_PURPOSE, value: huks.HuksKeyPurpose.HUKS_KEY_PURPOSE_ENCRYPT },
      { tag: huks.HuksTag.HUKS_TAG_PADDING, value: huks.HuksKeyPadding.HUKS_PADDING_NONE },
      { tag: huks.HuksTag.HUKS_TAG_BLOCK_MODE, value: huks.HuksCipherMode.HUKS_MODE_GCM },
      { tag: huks.HuksTag.HUKS_TAG_NONCE, value: nonce },
      { tag: huks.HuksTag.HUKS_TAG_ASSOCIATED_DATA, value: AAD_BYTES },
    ],
    inData: inData,
  };
}

function makeDecryptOptions(nonce: Uint8Array, aeadTag: Uint8Array, inData?: Uint8Array): huks.HuksOptions {
  return {
    properties: [
      { tag: huks.HuksTag.HUKS_TAG_ALGORITHM, value: huks.HuksKeyAlg.HUKS_ALG_AES },
      { tag: huks.HuksTag.HUKS_TAG_KEY_SIZE, value: huks.HuksKeySize.HUKS_AES_KEY_SIZE_256 },
      { tag: huks.HuksTag.HUKS_TAG_PURPOSE, value: huks.HuksKeyPurpose.HUKS_KEY_PURPOSE_DECRYPT },
      { tag: huks.HuksTag.HUKS_TAG_PADDING, value: huks.HuksKeyPadding.HUKS_PADDING_NONE },
      { tag: huks.HuksTag.HUKS_TAG_BLOCK_MODE, value: huks.HuksCipherMode.HUKS_MODE_GCM },
      { tag: huks.HuksTag.HUKS_TAG_NONCE, value: nonce },
      { tag: huks.HuksTag.HUKS_TAG_ASSOCIATED_DATA, value: AAD_BYTES },
      { tag: huks.HuksTag.HUKS_TAG_AE_TAG, value: aeadTag },
    ],
    inData: inData,
  };
}

async function ensureKeyExists(): Promise<void> {
  let exists = false;
  try {
    exists = await huks.isKeyItemExist(KEY_ALIAS, { properties: [] });
  } catch (_) {
    exists = false;
  }
  if (!exists) {
    await huks.generateKeyItem(KEY_ALIAS, makeKeyGenOptions());
    hilog.info(DOMAIN, TAG, 'Generated HUKS AES-256-GCM key');
  }
}

async function randomNonce(): Promise<Uint8Array> {
  const rand = cryptoFramework.createRandom();
  const blob = await rand.generateRandom(NONCE_LEN);
  return blob.data;
}

async function ensureDir(path: string): Promise<void> {
  try {
    const exists = await fs.access(path);
    if (!exists) {
      await fs.mkdir(path);
    }
  } catch (_) {
    try {
      await fs.mkdir(path);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'mkdir skipped: %{public}s', JSON.stringify(e));
    }
  }
}

let tmpWriteSeq: number = 0;

async function atomicWriteBytes(targetPath: string, data: Uint8Array): Promise<void> {
  tmpWriteSeq += 1;
  const tmpPath = `${targetPath}.${Date.now()}.${tmpWriteSeq}.tmp`;
  let file: fs.File | null = null;
  try {
    file = await fs.open(tmpPath, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
    await fs.write(file.fd, data.buffer as ArrayBuffer, { offset: data.byteOffset, length: data.byteLength });
    await fs.fsync(file.fd);
    await fs.close(file);
    file = null;
    await fs.rename(tmpPath, targetPath);
  } catch (err) {
    if (file !== null) {
      try {
        await fs.close(file);
      } catch (_) {}
    }
    try {
      if (await fs.access(tmpPath)) {
        await fs.unlink(tmpPath);
      }
    } catch (_) {}
    throw err as Error;
  }
}

async function readAllBytes(targetPath: string): Promise<Uint8Array> {
  const st = await fs.stat(targetPath);
  const buf = new ArrayBuffer(st.size);
  const file = await fs.open(targetPath, fs.OpenMode.READ_ONLY);
  try {
    await fs.read(file.fd, buf, { offset: 0, length: st.size });
  } finally {
    await fs.close(file);
  }
  return new Uint8Array(buf);
}

/**
 * Encrypts sensitive WireGuard config payloads (PrivateKey + PresharedKey + peer config)
 * using HarmonyOS HUKS AES-256-GCM.
 * Both EntryAbility and VpnExtAbility share the same app UID so VpnExtAbility decrypts
 * directly from the app sandbox without ever transmitting keys over Want or RPC.
 */
export class SecretVault {
  private filesDir: string;

  constructor(appFilesDir: string) {
    this.filesDir = appFilesDir;
  }

  private secretPath(id: string): string {
    return `${this.filesDir}/${SECRETS_DIR}/${id}.enc`;
  }

  async saveEncryptedConfig(id: string, confText: string): Promise<void> {
    await ensureKeyExists();
    await ensureDir(`${this.filesDir}/${SECRETS_DIR}`);

    const encoder = util.TextEncoder.create();
    const plaintext = encoder.encodeInto(confText);
    const nonce = await randomNonce();

    try {
      const initRes = await huks.initSession(KEY_ALIAS, makeEncryptOptions(nonce));
      const handle = initRes.handle;
      let finRes: huks.HuksReturnResult;
      try {
        finRes = await huks.finishSession(handle, makeEncryptOptions(nonce, plaintext));
      } catch (err) {
        try {
          await huks.abortSession(handle, { properties: [] });
        } catch (_) {}
        throw err as Error;
      }
      const cipherWithTag = finRes.outData;
      if (!cipherWithTag || cipherWithTag.length < TAG_LEN) {
        throw new Error('HUKS encrypt returned invalid buffer');
      }
      // Binary format: [magic:1][ver:1][nonce:12][ciphertext+tag:N]
      const packed = new Uint8Array(2 + NONCE_LEN + cipherWithTag.length);
      packed[0] = FILE_MAGIC;
      packed[1] = FILE_VERSION;
      packed.set(nonce, 2);
      packed.set(cipherWithTag, 2 + NONCE_LEN);
      await atomicWriteBytes(this.secretPath(id), packed);
    } finally {
      zeroBytes(plaintext);
    }
  }

  async loadDecryptedConfig(id: string): Promise<string> {
    await ensureKeyExists();
    const packed = await readAllBytes(this.secretPath(id));
    if (packed.length < 2 + NONCE_LEN + TAG_LEN || packed[0] !== FILE_MAGIC || packed[1] !== FILE_VERSION) {
      throw new Error('加密配置格式无效或已损坏');
    }
    const nonce = packed.slice(2, 2 + NONCE_LEN);
    const cipherWithTag = packed.slice(2 + NONCE_LEN);
    const cipherLen = cipherWithTag.length - TAG_LEN;
    const cipherOnly = cipherWithTag.slice(0, cipherLen);
    const tag = cipherWithTag.slice(cipherLen);

    const initRes = await huks.initSession(KEY_ALIAS, makeDecryptOptions(nonce, tag));
    const handle = initRes.handle;
    let finRes: huks.HuksReturnResult;
    try {
      finRes = await huks.finishSession(handle, makeDecryptOptions(nonce, tag, cipherOnly));
    } catch (err) {
      try {
        await huks.abortSession(handle, { properties: [] });
      } catch (_) {}
      throw err as Error;
    }
    const plain = finRes.outData;
    if (!plain) {
      throw new Error('HUKS decrypt returned empty payload');
    }
    try {
      const decoder = util.TextDecoder.create('utf-8');
      return decoder.decodeToString(plain);
    } finally {
      zeroBytes(plain);
    }
  }

  async saveEncryptedCredentials(id: string, jsonPayload: string): Promise<void> {
    await this.saveEncryptedConfig(`${id}_creds`, jsonPayload);
  }

  async loadDecryptedCredentials(id: string): Promise<string | null> {
    const path = this.secretPath(`${id}_creds`);
    try {
      const exists = await fs.access(path);
      if (!exists) {
        return null;
      }
      return await this.loadDecryptedConfig(`${id}_creds`);
    } catch (_) {
      return null;
    }
  }

  async saveEncryptedState(id: string, stateJson: string): Promise<void> {
    await this.saveEncryptedConfig(`${id}_ts_state`, stateJson);
  }

  async loadDecryptedState(id: string): Promise<string | null> {
    const path = this.secretPath(`${id}_ts_state`);
    try {
      const exists = await fs.access(path);
      if (!exists) {
        return null;
      }
      return await this.loadDecryptedConfig(`${id}_ts_state`);
    } catch (_) {
      return null;
    }
  }

  async deleteSecret(id: string): Promise<void> {
    for (const key of [id, `${id}_creds`, `${id}_ts_state`, `${id}_cert`, `${id}_key`]) {
      const path = this.secretPath(key);
      try {
        if (await fs.access(path)) {
          await fs.unlink(path);
        }
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'deleteSecret skipped: %{public}s', JSON.stringify(e));
      }
    }
  }
}
