package core

import (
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
