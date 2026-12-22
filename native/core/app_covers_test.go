package core

import (
	"bytes"
	"crypto/aes"
	"crypto/cipher"
	"encoding/hex"
	"testing"
)

func TestNativeAvatarCacheKeyStableForSameURL(t *testing.T) {
	first := nativeAvatarCacheKey("missav", "kaede_huua", "https://example.com/kaede_huua.jpg")
	second := nativeAvatarCacheKey("missav", "kaede_huua", "https://example.com/kaede_huua.jpg")
	if first != second {
		t.Fatalf("相同演员相同 URL 的 key 应稳定：%s != %s", first, second)
	}
}

func TestNativeAvatarCacheKeyChangesWithURL(t *testing.T) {
	old := nativeAvatarCacheKey("missav", "kaede_huua", "https://old.example.com/avatar.jpg")
	updated := nativeAvatarCacheKey("missav", "kaede_huua", "https://new.example.com/avatar.jpg")
	if old == updated {
		t.Fatal("换头像 URL 后 key 必须变化，否则会命中旧图导致头像重复")
	}
}

func TestNativeAvatarCacheKeyIsolatesActresses(t *testing.T) {
	one := nativeAvatarCacheKey("missav", "kaede_huua", "https://example.com/avatar.jpg")
	two := nativeAvatarCacheKey("missav", "kanematu_kiho", "https://example.com/avatar.jpg")
	if one == two {
		t.Fatal("不同演员即使 URL 相同也应使用不同 key")
	}
}

func TestNativeAvatarCacheKeyIsLoadableHex(t *testing.T) {
	key := nativeAvatarCacheKey("missav", "kaede_huua", "https://example.com/avatar.jpg")
	raw, err := hex.DecodeString(key)
	if err != nil || len(raw) != 32 {
		t.Fatalf("key 必须是 32 字节十六进制以便缓存加载器识别：key=%s err=%v", key, err)
	}
}

func TestNativeDecodeFruitPieCover(t *testing.T) {
	plain := make([]byte, 333)
	copy(plain, []byte{0xff, 0xd8, 0xff, 0xe1, 0x00, 0x18, 'E', 'x', 'i', 'f'})
	for index := 10; index < len(plain); index++ {
		plain[index] = byte(index * 7)
	}
	block, err := aes.NewCipher([]byte("saIZXc4yMvq0Iz56"))
	if err != nil {
		t.Fatal(err)
	}
	padded := Pkcs7Pad(append([]byte(nil), plain...), aes.BlockSize)
	sealed := make([]byte, len(padded))
	cipher.NewCBCEncrypter(block, []byte("kbJYtBJUECT0oyjo")).CryptBlocks(sealed, padded)

	if got := nativeDecodeCover(sealed); !bytes.Equal(got, plain) {
		t.Fatalf("水果派加密封面应解出原始图片：got %d bytes, want %d", len(got), len(plain))
	}
	if got := nativeDecodeCover(plain); !bytes.Equal(got, plain) {
		t.Fatal("未加密图片应原样返回")
	}
	random := bytes.Repeat([]byte{0x5a}, 32)
	if got := nativeDecodeCover(random); !bytes.Equal(got, random) {
		t.Fatal("无法识别的数据不应被改写")
	}
}
