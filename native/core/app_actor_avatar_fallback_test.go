package core

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func TestAvatarNormalize(t *testing.T) {
	cases := []struct {
		in   string
		want string
	}{
		{"  瀬戸　環奈  ", "濑户环奈"},
		{"瀬戸環奈（〇〇）", "濑户环奈"},
		{"ＡＢＣ　１２３", "abc123"},
		{"小明[特别出演]", "小明"},
		{"劉德華", "刘德华"},
		{"篠崎沙帆", "筱崎沙帆"}, // gfriends 库名(篠) 与 App 显示名(筱) 归一到同一值
		{"筱崎沙帆", "筱崎沙帆"},
		{"瀬戸環奈", "濑户环奈"}, // 日文旧字体表（OpenCC 不覆盖）
		{"楊冪", "杨幂"},       // OpenCC 全表（原手写小表之外的标准繁体字）
		{"蔡依林", "蔡依林"},   // 简体不受影响
	}
	for _, c := range cases {
		if got := avatarNormalize(c.in); got != c.want {
			t.Errorf("avatarNormalize(%q) = %q, want %q", c.in, got, c.want)
		}
	}
}

func TestAvatarCacheKeySeparatesProvider(t *testing.T) {
	f := &actorAvatarFallback{}
	base := f.cacheKey("missav", "star-1", "gfriends")
	if base == f.cacheKey("missav", "star-1", "wikipedia") {
		t.Fatal("different providers must use different cache keys")
	}
	if base == f.cacheKey("other", "star-1", "gfriends") {
		t.Fatal("different sources must use different cache keys")
	}
	if base == f.cacheKey("missav", "star-2", "gfriends") {
		t.Fatal("different actress ids must use different cache keys")
	}
	// 同一 (source,id,provider) 必须稳定。
	if base != f.cacheKey("missav", "star-1", "gfriends") {
		t.Fatal("cache key must be stable")
	}
}

func TestAvatarFallbackRateLimit(t *testing.T) {
	f := newActorAvatarFallback(t.TempDir(), nil)
	provider := "gfriends"
	if f.disabledThisSession(provider) {
		t.Fatal("no failures yet, should not be disabled")
	}
	// 4 次里 3 次失败 → 75% > 50%，本会话应跳过。
	for i := 0; i < 4; i++ {
		f.record(provider, i == 0)
	}
	if !f.disabledThisSession(provider) {
		t.Fatal("failure rate > 50% with enough samples should disable provider")
	}
	// 另一个 provider 不受影响。
	if f.disabledThisSession("wikipedia") {
		t.Fatal("other provider must not be disabled")
	}
}

func TestProviderOrder(t *testing.T) {
	want := []string{"gfriends", "wikipedia", "theporndb", "tmdb"}
	if len(actorAvatarProviders) != len(want) {
		t.Fatalf("provider count = %d, want %d", len(actorAvatarProviders), len(want))
	}
	for i := range want {
		if actorAvatarProviders[i] != want[i] {
			t.Fatalf("provider[%d] = %s, want %s (order is fixed)", i, actorAvatarProviders[i], want[i])
		}
	}
}

func TestParseGfriendsFiletree(t *testing.T) {
	// 模拟新版 Filetree.json：楓ふうあ 在多个分类重复（同一张脸），应去重为一条。
	raw := `{"Content":{
		"7-S1":{"楓ふうあ.jpg":"AI-Fix-楓ふうあ.jpg?t=1","佐々木さき.jpg":"x.jpg"},
		"0-Hand-Storage":{"楓ふうあ.jpg":"楓ふうあ.jpg?t=2"},
		"z-DMM(骑)":{"花城つき.jpg":"y.jpg"}
	}}`
	var tree struct {
		Content map[string]map[string]json.RawMessage `json:"Content"`
	}
	if err := json.Unmarshal([]byte(raw), &tree); err != nil {
		t.Fatal(err)
	}
	got := parseGfriendsFiletree(tree.Content)

	// 按名字归一化后统计楓ふうあ命中次数，应为 1。
	target := avatarNormalize("楓ふうあ")
	hits := 0
	var url string
	for _, c := range got {
		if avatarNormalize(c.Name) == target {
			hits++
			url = c.URL
		}
	}
	if hits != 1 {
		t.Fatalf("楓ふうあ candidates = %d, want 1 (dedup)", hits)
	}
	if !strings.Contains(url, "Content/0-Hand-Storage/") || !strings.HasSuffix(url, "/%E6%A5%93%E3%81%B5%E3%81%86%E3%81%82.jpg") {
		t.Fatalf("unexpected avatar URL: %s", url)
	}
	// 花城つき 也应作为一个独立候选存在。
	found := false
	for _, c := range got {
		if avatarNormalize(c.Name) == avatarNormalize("花城つき") {
			found = true
		}
	}
	if !found {
		t.Fatal("花城つき candidate missing")
	}
}

// withGfriendsURL 临时把索引地址指向测试服务，结束后恢复。
func withGfriendsURL(t *testing.T, url string) {
	t.Helper()
	original := gfriendsFiletreeURL
	gfriendsFiletreeURL = url
	t.Cleanup(func() { gfriendsFiletreeURL = original })
}

func testFiletreeJSON(names ...string) []byte {
	files := make(map[string]map[string]string)
	cat := map[string]string{}
	for _, n := range names {
		cat[n+".jpg"] = n + ".jpg"
	}
	files["test-cat"] = cat
	raw, _ := json.Marshal(map[string]any{"Content": files})
	return raw
}

// 缓存命中后不再请求网络：第二次调用请求计数不增加。
func TestGfriendsIndexCacheHit(t *testing.T) {
	var hits int32
	body := testFiletreeJSON("楓ふうあ", "瀬戸環奈")
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		atomic.AddInt32(&hits, 1)
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write(body)
	}))
	defer srv.Close()
	withGfriendsURL(t, srv.URL+"/Filetree.json")

	f := newActorAvatarFallback(t.TempDir(), srv.Client())
	for i := 0; i < 3; i++ {
		content, err := f.loadGfriendsIndex(context.Background())
		if err != nil {
			t.Fatalf("call %d: %v", i, err)
		}
		if len(content) == 0 {
			t.Fatalf("call %d: empty content", i)
		}
	}
	if got := atomic.LoadInt32(&hits); got != 1 {
		t.Fatalf("network hits = %d, want 1 (cache must be reused)", got)
	}
}

// 缓存过期后重新下载。
func TestGfriendsIndexRefreshAfterExpiry(t *testing.T) {
	var hits int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		atomic.AddInt32(&hits, 1)
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write(testFiletreeJSON("楓ふうあ"))
	}))
	defer srv.Close()
	withGfriendsURL(t, srv.URL+"/Filetree.json")

	f := newActorAvatarFallback(t.TempDir(), srv.Client())
	if _, err := f.loadGfriendsIndex(context.Background()); err != nil {
		t.Fatal(err)
	}
	// 把缓存 mtime 改到 TTL 之外，模拟过期。
	cachePath := filepath.Join(f.directory, gfriendsIndexCacheName)
	old := time.Now().Add(-gfriendsIndexTTL - time.Hour)
	if err := os.Chtimes(cachePath, old, old); err != nil {
		t.Fatal(err)
	}
	if _, err := f.loadGfriendsIndex(context.Background()); err != nil {
		t.Fatal(err)
	}
	if got := atomic.LoadInt32(&hits); got != 2 {
		t.Fatalf("network hits = %d, want 2 (expired cache must refresh)", got)
	}
}

// 下载失败时降级用过期缓存，不返回错误、不留空头像。
func TestGfriendsIndexFallbackToStaleCache(t *testing.T) {
	body := testFiletreeJSON("楓ふうあ", "佐藤")
	var fail atomic.Bool
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if fail.Load() {
			http.Error(w, "boom", http.StatusInternalServerError)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write(body)
	}))
	defer srv.Close()
	withGfriendsURL(t, srv.URL+"/Filetree.json")

	f := newActorAvatarFallback(t.TempDir(), srv.Client())
	if _, err := f.loadGfriendsIndex(context.Background()); err != nil {
		t.Fatal(err)
	}
	cachePath := filepath.Join(f.directory, gfriendsIndexCacheName)
	old := time.Now().Add(-gfriendsIndexTTL - time.Hour)
	if err := os.Chtimes(cachePath, old, old); err != nil {
		t.Fatal(err)
	}

	fail.Store(true)
	content, err := f.loadGfriendsIndex(context.Background())
	if err != nil {
		t.Fatalf("stale cache should be used, got error: %v", err)
	}
	if len(content) == 0 || len(content["test-cat"]) != 2 {
		t.Fatalf("stale cache content wrong: %v", content)
	}
}

// 索引下载可占用超过 provider 5s 的预算：模拟慢服务 5.3s 后返回，应成功而非被 5s 掐断。
func TestGfriendsIndexTimeoutBeyondProvider(t *testing.T) {
	if testing.Short() {
		t.Skip("slow test")
	}
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		time.Sleep(5300 * time.Millisecond)
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write(testFiletreeJSON("楓ふうあ"))
	}))
	defer srv.Close()
	withGfriendsURL(t, srv.URL+"/Filetree.json")

	f := newActorAvatarFallback(t.TempDir(), srv.Client())
	// 模拟 tryProvider 给 gfriends 的放宽预算（见 tryProvider 中 budget 分支）。
	ctx, cancel := context.WithTimeout(context.Background(), gfriendsIndexTimeout+avatarFallbackProviderTimeout)
	defer cancel()
	start := time.Now()
	if _, err := f.loadGfriendsIndex(ctx); err != nil {
		t.Fatalf("slow index download should succeed: %v", err)
	}
	if elapsed := time.Since(start); elapsed < 5*time.Second {
		t.Fatalf("test did not actually exercise the slow path: %v", elapsed)
	}
	fmt.Fprintln(os.Stderr, "slow index path ok")
}

// 主名 + 模块别名 + 用户别名都进入等价名集合；括号内的原名片段也单独展开。
func TestAvatarNameSet(t *testing.T) {
	in := actorAvatarFallbackInput{
		Name:        "枫可怜 (田中柠檬)",
		NameAliases: []string{"楓カレン", "田中レモン"},
		Aliases:     map[string]string{" externally ": "枫可怜"},
	}
	set := avatarNameSet(in)
	// 片假名归一到平假名：楓カレン → 枫かれん，田中レモン → 田中れもん。
	for _, want := range []string{"枫可怜", "田中柠檬", "枫かれん", "田中れもん"} {
		if !set[want] {
			t.Errorf("avatarNameSet missing %q; got %v", want, set)
		}
	}
}

// 日文新字体 釈 → 释，应与简体主名归一到同一值。
func TestAvatarNormalizeJapaneseShinjitai(t *testing.T) {
	if got, want := avatarNormalize("釈アリス"), avatarNormalize("释アリス"); got != want {
		t.Fatalf("釈アリス normalized %q, 释アリス %q; want equal", got, want)
	}
	// 片假名/平假名等价。
	if got, want := avatarNormalize("カレン"), avatarNormalize("かれん"); got != want {
		t.Fatalf("カレン %q != かれん %q", got, want)
	}
}

// 端到端：主名是简体，gfriends 候选是日文新字体，通过归一化命中并缓存。
func TestTryProviderMatchesViaNormalizedAlias(t *testing.T) {
	var hits int32
	tree := testFiletreeJSON("釈アリス")
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if strings.Contains(r.URL.Path, "Filetree") {
			atomic.AddInt32(&hits, 1)
			_, _ = w.Write(tree)
			return
		}
		// 头像下载：返回最小合法 jpg。
		w.Header().Set("Content-Type", "image/jpeg")
		_, _ = w.Write([]byte{0xFF, 0xD8, 0xFF, 0xD9})
	}))
	defer srv.Close()
	withGfriendsURL(t, srv.URL+"/Filetree.json")

	f := newActorAvatarFallback(t.TempDir(), srv.Client())
	// 候选 URL 需要指向本地服务：改写 Filetree 的 raw 域名不可行，这里只验证归一化相等。
	// 归一化后 target(释アリス) 与候选(釈アリス) 应相等，故等价名集合包含候选名。
	in := actorAvatarFallbackInput{Name: "释アリス"}
	set := avatarNameSet(in)
	content, err := f.loadGfriendsIndex(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	matched := false
	for _, c := range parseGfriendsFiletree(content) {
		if set[avatarNormalize(c.Name)] {
			matched = true
		}
	}
	if !matched {
		t.Fatal("简体主名应通过归一化命中库里的日文新字体候选")
	}
}

// 查询类 provider 用主名 + 所有别名分别当搜索词；主名中文、别名日文都要进搜索词。
func TestAvatarSearchTerms(t *testing.T) {
	in := actorAvatarFallbackInput{
		Name:        "枫可怜 (田中柠檬)",
		NameAliases: []string{"楓カレン (田中レモン)"},
		Aliases:     map[string]string{"枫可怜": "枫可怜"},
	}
	terms := avatarSearchTerms(in)
	want := map[string]bool{"枫可怜": true, "田中柠檬": true, "楓カレン": true, "田中レモン": true}
	got := map[string]bool{}
	for _, term := range terms {
		got[term] = true
	}
	for w := range want {
		if !got[w] {
			t.Errorf("search terms missing %q; got %v", w, terms)
		}
	}
}

// 回归：全局别名表绝不能泄漏成「每个演员」的匹配目标。
// 2.0.161 曾把整张表展开，导致古东まりこ/椎名由奈/彩月七绪都命中
// 字典里的「河北彩花」，显示同一张头像。这里锁死隔离性。
func TestAliasTableDoesNotLeakAcrossActresses(t *testing.T) {
	globalAliases := map[string]string{
		"セト カンナ": "濑户环奈",
		"瀬戸環奈":   "濑户环奈",
		"河北彩花":   "河北彩花",
	}

	actors := []actorAvatarFallbackInput{
		{Name: "古东まりこ"},
		{Name: "椎名由奈", NameAliases: []string{"椎名ゆな"}},
		{Name: "彩月七绪"},
	}
	for _, in := range actors {
		set := avatarNameSet(in)
		// 别名表里的规范名不应成为这些演员的目标。
		for _, leak := range []string{"濑户环奈", "河北彩花"} {
			if set[leak] {
				t.Errorf("actor %q 的等价名集合泄漏了别名表项 %q: %v", in.Name, leak, set)
			}
		}
		// 演员自己的名字必须保留。
		if !set[avatarNormalize(in.Name)] {
			t.Errorf("actor %q 自己的名字丢失: %v", in.Name, set)
		}
	}

	// 只有当演员自己的名字命中别名表 key 时，才补入对应规范名。
	match := actorAvatarFallbackInput{Name: "瀬戸環奈", Aliases: globalAliases}
	if got := avatarNameSet(match); !got[avatarNormalize("濑户环奈")] {
		t.Errorf("命中别名表 key 后应补入规范名，got %v", got)
	}
}

// 回归：加载过的头像（已落盘缓存）必须一直可用，即使其 provider 本会话被判为高失败率禁用。
// 旧实现把 disabledThisSession 检查放在 cache 查询之前，导致「加载过的头像过一会儿又消失」。
func TestLookupCacheHitIgnoresSessionDisabledProvider(t *testing.T) {
	f := newActorAvatarFallback(t.TempDir(), nil)
	in := actorAvatarFallbackInput{SourceID: "missav", ID: "star-1", Name: "枫可怜"}

	// 在 gfriends 的缓存 key 下写一张有效头像，模拟「曾经成功加载过」。
	key := f.cacheKey(in.SourceID, in.ID, "gfriends")
	cached := filepath.Join(f.directory, key+".img")
	if err := writeNativeCacheFile(cached, []byte{0xFF, 0xD8, 0xFF, 0xD9}); err != nil {
		t.Fatal(err)
	}

	// 把 gfriends 判为高失败率、本会话禁用；其余 provider 无缓存且 client 为 nil。
	for i := 0; i < 4; i++ {
		f.record("gfriends", i == 0)
	}
	if !f.disabledThisSession("gfriends") {
		t.Fatal("gfriends should be disabled this session")
	}

	path, provider, err := f.lookup(context.Background(), in)
	if err != nil {
		t.Fatalf("cached avatar must still be returned despite disabled provider: %v", err)
	}
	if provider != "gfriends" || path != cached {
		t.Fatalf("want cached gfriends avatar %q, got provider=%q path=%q", cached, provider, path)
	}
}

// 回归：搜索词同样不能包含别名表里的其他演员名字，且必须封顶。
func TestSearchTermsIsolatedAndCapped(t *testing.T) {
	globalAliases := map[string]string{
		"セト カンナ": "濑户环奈", "河北彩花": "河北彩花",
		"もりやまゆい": "森山由衣", "森山 由衣": "森山由衣",
	}
	in := actorAvatarFallbackInput{Name: "古东まりこ", Aliases: globalAliases}
	terms := avatarSearchTerms(in)
	for _, term := range terms {
		for _, leak := range []string{"濑户环奈", "河北彩花", "森山由衣"} {
			if term == leak {
				t.Errorf("搜索词泄漏了别名表项 %q: %v", leak, terms)
			}
		}
	}
	if len(terms) > avatarMaxSearchTerms {
		t.Errorf("搜索词 %d 超过上限 %d: %v", len(terms), avatarMaxSearchTerms, terms)
	}
}
