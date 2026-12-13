package core

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"sync"
	"time"

	"golang.org/x/text/unicode/norm"
)

// 演员头像外部回退：可选装饰项，只产出展示用头像，不写回 Actress 实体。
// 固定 provider 顺序：gfriends → wikipedia → theporndb → tmdb，命中即停。
// 缓存 key = sha256(sourceId + id + provider)，与源站头像缓存（covers-v1）完全分离。

const (
	avatarFallbackProviderTimeout = 5 * time.Second
	// 整轮兜底超时必须大于 gfriends 索引下载预算，否则冷缓存下索引还没下完就被掐断。
	avatarFallbackRoundTimeout = gfriendsIndexTimeout + 10*time.Second
	avatarFallbackMaxBytes     = 8 << 20

	// gfriends 索引（Filetree.json）体积较大（数 MB），单独放宽下载预算；
	// 索引落盘缓存避免每次查头像都全量下载。
	gfriendsIndexTimeout   = 20 * time.Second      // 索引下载独立超时（不受 provider/round 短超时限制）
	gfriendsIndexMaxBytes  = 24 << 20              // 索引上限高于普通头像源响应
	gfriendsIndexCacheName = "gfriends-index-v1.json"
	gfriendsIndexTTL       = 7 * 24 * time.Hour    // 索引缓存有效期；过期后仍可作降级兜底
)

var actorAvatarProviders = []string{"gfriends", "wikipedia", "theporndb", "tmdb"}

// 每个 provider 本会话的失败统计；样本>=4 且失败率>50% 时本会话跳过。
type avatarFallbackStat struct {
	fail  int
	total int
}

type actorAvatarFallback struct {
	directory string
	client    *http.Client
	mu        sync.Mutex
	stats     map[string]*avatarFallbackStat
}

func newActorAvatarFallback(directory string, client *http.Client) *actorAvatarFallback {
	return &actorAvatarFallback{
		// v2：2.0.161 的别名表污染把错误头像写进了 v1 缓存，换代令其失效。
		directory: filepath.Join(directory, "actor-avatars-v2"),
		client:    client,
		stats:     map[string]*avatarFallbackStat{},
	}
}

// avatarNormalize 严格归一化：去括号内容 + NFKC（全角转半角）+ 繁简/日文旧字体归一 + 小写。
// 只用于「完全相等」匹配，不做模糊/前缀/包含。
//
// 归一分两层：
//  1. avatarSimplifiedOpenCC：OpenCC 标准繁体→简体全表（生成文件，覆盖 3221 字）。
//  2. avatarSimplifiedJapanese：日文旧字体/异体字（OpenCC 不覆盖，如 瀬戸沢変篠）。
// 日文表优先，用于纠正 OpenCC 与目标写法不一致的字（如 篠 OpenCC→筿，这里→筱）。
// 这样站源显示名与 gfriends/Wikipedia 等库里的名字写法差异可自动对齐，无需逐演员补表。
var avatarParenPattern = regexp.MustCompile(`\([^)]*\)|\[[^\]]*\]|（[^）]*）|【[^】]*】`)

var avatarSimplifiedJapanese = map[rune]rune{
	'瀬': '濑', '戸': '户', '亜': '亚', '沢': '泽', '抜': '拔',
	'変': '变', '辺': '边', '鉄': '铁', '薬': '药', '楽': '乐',
	'発': '发', '豊': '丰', '篠': '筱',
	// 追加：日文新字体/略字 → 简体（OpenCC 繁简表不覆盖这些日文特有字形）。
	'釈': '释', '桜': '樱', '仮': '假', '弁': '辨',
	'実': '实', '権': '权', '図': '图', '団': '团', '囲': '围',
	'単': '单', '対': '对', '転': '转', '帰': '归', '応': '应',
	'総': '总', '経': '经', '済': '济', '営': '营', '売': '卖', '県': '县',
}

func avatarSimplifyRune(r rune) rune {
	if simplified, ok := avatarSimplifiedJapanese[r]; ok {
		return simplified
	}
	if simplified, ok := avatarSimplifiedOpenCC[r]; ok {
		return simplified
	}
	return r
}

func avatarNormalize(name string) string {
	text := avatarParenPattern.ReplaceAllString(strings.TrimSpace(name), "")
	text = norm.NFKC.String(text)
	text = strings.Map(func(r rune) rune {
		r = avatarSimplifyRune(r)
		// 片假名 → 平假名（U+30A1..U+30F6 与对应平假名相差 0x60），
		// 让「カレン」与「かれん」等同，扩大译名/假名写法的命中面。
		if r >= 0x30A1 && r <= 0x30F6 {
			r -= 0x60
		}
		if unicodeIsSpace(r) {
			return ' '
		}
		return toLowerRune(r)
	}, text)
	return strings.Map(func(r rune) rune {
		if unicodeIsSpace(r) {
			return -1
		}
		return r
	}, text)
}

func unicodeIsSpace(r rune) bool { return r == ' ' || r == '\t' || r == '\n' || r == '\r' }

func toLowerRune(r rune) rune {
	if r >= 'A' && r <= 'Z' {
		return r + ('a' - 'A')
	}
	return r
}

// actorAvatarCandidate 外部资料源返回的候选（名字 + 头像 URL）。
type actorAvatarCandidate struct {
	Name string `json:"name"`
	URL  string `json:"url"`
}

// actorAvatarFallbackInput 请求参数。
type actorAvatarFallbackInput struct {
	SourceID string `json:"sourceId"`
	ID       string `json:"id"`
	Name     string `json:"name"`
	// NameAliases 是站源模块返回的演员别名列表（如「枫可怜 (田中柠檬)」拆出的「田中柠檬」）。
	// 它们与主名是同一人的等价写法，任一命中即算匹配，扩大外部头像命中面。
	NameAliases []string          `json:"nameAliases"`
	Aliases     map[string]string `json:"aliases"` // 用户/内置别名表：原名 → 规范名
	TMDBKey     string            `json:"tmdbKey"`
	PorndbToken string            `json:"porndbToken"`
}

// lookup 依次尝试各 provider。返回展示用 path 与 provider 标记。
func (f *actorAvatarFallback) lookup(ctx context.Context, in actorAvatarFallbackInput) (string, string, error) {
	targets := avatarNameSet(in)
	if len(targets) == 0 {
		return "", "", errors.New("演员名为空")
	}

	// 第一轮：只读本地已持久化的头像缓存，命中即返回。
	// 外部头像缓存无 TTL、只受「清除所有外部头像缓存」手动清除；即使某 provider
	// 本会话被判为高失败率而禁用，其曾经成功缓存过的头像也必须继续显示——
	// 否则会出现「加载过的头像过一会儿又变回首字」。这一轮纯读盘，不查网络、
	// 不受会话禁用与整轮超时影响。
	for _, provider := range actorAvatarProviders {
		key := f.cacheKey(in.SourceID, in.ID, provider)
		if cached := f.cachedPath(key); cached != "" {
			return cached, provider, nil
		}
	}

	ctx, cancel := context.WithTimeout(ctx, avatarFallbackRoundTimeout)
	defer cancel()

	// 第二轮：缓存未命中，才逐个 provider 在线查询（此时才应用会话禁用）。
	for _, provider := range actorAvatarProviders {
		if ctx.Err() != nil {
			return "", "", ctx.Err()
		}
		if f.disabledThisSession(provider) {
			continue
		}
		key := f.cacheKey(in.SourceID, in.ID, provider)
		path, ok := f.tryProvider(ctx, provider, in, targets, avatarSearchTerms(in), key)
		f.record(provider, ok)
		if ok && path != "" {
			return path, provider, nil
		}
	}
	return "", "", errors.New("外部头像源均未命中")
}

// avatarOwnNames 返回「属于当前演员自己」的名字：主名 + 模块别名。
// 这些才是该演员的等价写法，可安全用于匹配。
// 注意：全局别名表（in.Aliases）不属于这里——它是所有演员共享的字典，
// 直接展开会让每个演员都命中字典里的每一个名字（曾导致所有演员显示同一张头像）。
func avatarOwnNames(in actorAvatarFallbackInput) []string {
	out := []string{in.Name}
	out = append(out, in.NameAliases...)
	return out
}

// avatarNameSet 构造演员的所有等价名字（归一化后集合）。任一等价名与外部候选相等即命中。
// 来源仅限「当前演员自己」的名字：主名 + 模块别名 + 各自括号内的片段。
//
// 全局别名表（in.Aliases：原名→规范名）按「字典」方式使用：只有当演员自己的某个名字
// 归一化后命中表里的 key，才把对应 value（规范名）补进集合；绝不展开整张表。
// 否则字典里的每个名字都会变成每个演员的 target，导致所有演员命中同一张头像。
func avatarNameSet(in actorAvatarFallbackInput) map[string]bool {
	set := map[string]bool{}
	add := func(raw string) {
		// 整名 + 去括号（avatarNormalize 内部已去括号），再补各括号内的片段。
		for _, variant := range avatarNameVariants(raw) {
			if normalized := avatarNormalize(variant); normalized != "" {
				set[normalized] = true
			}
		}
	}
	// 1) 只加入演员自己的名字。
	for _, name := range avatarOwnNames(in) {
		add(name)
	}
	// 2) 别名表只做「key 命中→补 value」的单次翻译，不展开整张表。
	//    快照自身集合再判断，避免表内 value 链式触发二次翻译。
	own := make(map[string]bool, len(set))
	for name := range set {
		own[name] = true
	}
	for key, value := range in.Aliases {
		if own[avatarNormalize(key)] {
			add(value)
		}
	}
	return set
}

// avatarMaxSearchTerms 限制查询类 provider 的搜索词数量。
// 真正导致卡顿的是旧版把全局别名表整体展开成 30+ 词；模块自己的别名通常仅 1-2 个。
// 封顶 6 足以覆盖「主名 + 2 个原名 + 各自括号片段」，再配合固定预算杜绝慢卡。
const avatarMaxSearchTerms = 6

// avatarQueryBudget 是查询类 provider（Wikipedia/TMDB/PornDB）查询所有搜索词的共享预算。
// 旧版按 len(searchTerms)*5s 放大，30 词就是 150s —— 详情页严重卡顿的根因之一。
const avatarQueryBudget = 10 * time.Second

// avatarSearchTerms 返回查询类 provider（Wikipedia/TMDB/PornDB）要逐个搜索的原始名字。
// 只用「当前演员自己」的名字（主名+模块别名），不展开全局别名表——后者曾让每个演员
// 搜遍字典里的所有名字，既是卡顿来源，也是错误命中来源。
func avatarSearchTerms(in actorAvatarFallbackInput) []string {
	seen := map[string]bool{}
	var out []string
	add := func(raw string) {
		for _, variant := range avatarNameVariants(raw) {
			v := strings.TrimSpace(variant)
			if v == "" || seen[v] {
				continue
			}
			seen[v] = true
			out = append(out, v)
			if len(out) >= avatarMaxSearchTerms {
				return
			}
		}
	}
	for _, name := range avatarOwnNames(in) {
		add(name)
		if len(out) >= avatarMaxSearchTerms {
			break
		}
	}
	return out
}

// avatarNameVariants 把一个名字拆成「整名 + 每个括号内的片段」，覆盖模块只保留主名、
// 原名在括号里的情况（如「枫可怜 (田中柠檬)」同时给出「枫可怜」和「田中柠檬」）。
func avatarNameVariants(raw string) []string {
	out := []string{raw}
	// 去掉全部括号后的主干，例如「楓カレン (田中レモン)」→「楓カレン」。
	if stripped := strings.TrimSpace(avatarParenPattern.ReplaceAllString(raw, "")); stripped != "" && stripped != raw {
		out = append(out, stripped)
	}
	// 成对的中/英文括号都拆一遍。
	for _, pattern := range []*regexp.Regexp{
		regexp.MustCompile(`[（(]([^（()）]+)[)）]`),
		regexp.MustCompile(`[\[【]([^\[\]【】]+)[\]】]`),
	} {
		for _, match := range pattern.FindAllStringSubmatch(raw, -1) {
			if len(match) > 1 && strings.TrimSpace(match[1]) != "" {
				out = append(out, match[1])
			}
		}
	}
	return out
}

func (f *actorAvatarFallback) cacheKey(sourceID, id, provider string) string {
	digest := sha256.Sum256([]byte(sourceID + "\x00" + id + "\x00" + provider))
	return hex.EncodeToString(digest[:])
}

func (f *actorAvatarFallback) cachedPath(key string) string {
	path := filepath.Join(f.directory, key+".img")
	if info, err := os.Stat(path); err == nil && info.Mode().IsRegular() && info.Size() > 0 {
		return path
	}
	return ""
}

func (f *actorAvatarFallback) disabledThisSession(provider string) bool {
	f.mu.Lock()
	defer f.mu.Unlock()
	stat := f.stats[provider]
	return stat != nil && stat.total >= 4 && stat.fail*100 > stat.total*50
}

func (f *actorAvatarFallback) record(provider string, success bool) {
	f.mu.Lock()
	defer f.mu.Unlock()
	stat := f.stats[provider]
	if stat == nil {
		stat = &avatarFallbackStat{}
		f.stats[provider] = stat
	}
	stat.total++
	if !success {
		stat.fail++
	}
}

// tryProvider 单 provider 查询 + 严格匹配 + 下载缓存。成功返回 path。
func (f *actorAvatarFallback) tryProvider(ctx context.Context, provider string, in actorAvatarFallbackInput, targets map[string]bool, searchTerms []string, key string) (string, bool) {
	// gfriends 冷缓存时要先下数 MB 索引再下头像，5s 预算不够；给足索引+头像两段预算。
	budget := avatarFallbackProviderTimeout
	if provider == "gfriends" {
		budget = gfriendsIndexTimeout + avatarFallbackProviderTimeout
	} else if len(searchTerms) > 1 {
		// 查询类 provider 多词共享一个固定预算，与词数无关，杜绝慢卡。
		budget = avatarQueryBudget
	}
	ctx, cancel := context.WithTimeout(ctx, budget)
	defer cancel()

	// 查询类 provider（Wikipedia/TMDB/PornDB）逐个等价名搜索并合并候选；
	// gfriends 是全量索引，只需一次、忽略搜索词。
	var candidates []actorAvatarCandidate
	if provider == "gfriends" {
		rows, err := f.candidates(ctx, provider, in, in.Name)
		if err != nil {
			return "", false
		}
		candidates = rows
	} else {
		for _, term := range searchTerms {
			if ctx.Err() != nil {
				break
			}
			rows, err := f.candidates(ctx, provider, in, term)
			if err == nil {
				candidates = append(candidates, rows...)
			}
		}
	}
	if len(candidates) == 0 {
		return "", false
	}
	// 严格匹配：候选名归一化后命中演员任一等价名即可。候选已按稳定顺序排序并去重，
	// 首个命中即返回——同一演员的多种等价写法指向同一张脸，取第一个稳定结果。
	matched := ""
	for _, candidate := range candidates {
		if candidate.URL == "" {
			continue
		}
		name := avatarNormalize(candidate.Name)
		if targets[name] {
			matched = candidate.URL
			break
		}
	}
	if matched == "" {
		return "", false
	}
	data, err := f.download(ctx, matched, provider)
	if err != nil {
		return "", false
	}
	if err := os.MkdirAll(f.directory, 0700); err != nil {
		return "", false
	}
	path := filepath.Join(f.directory, key+".img")
	if err := writeNativeCacheFile(path, data); err != nil {
		return "", false
	}
	return path, true
}

// candidates 各 provider 的候选查询。仅构造候选，匹配在 tryProvider 统一处理。
func (f *actorAvatarFallback) candidates(ctx context.Context, provider string, in actorAvatarFallbackInput, target string) ([]actorAvatarCandidate, error) {
	switch provider {
	case "gfriends":
		return f.gfriendsCandidates(ctx, target)
	case "wikipedia":
		return f.wikipediaCandidates(ctx, target)
	case "theporndb":
		return f.porndbCandidates(ctx, target, in.PorndbToken)
	case "tmdb":
		return f.tmdbCandidates(ctx, target, in.TMDBKey)
	}
	return nil, fmt.Errorf("未知头像源 %s", provider)
}

func (f *actorAvatarFallback) getJSON(ctx context.Context, endpoint, referer string, out any) error {
	body, err := f.getBytes(ctx, endpoint, referer, avatarFallbackMaxBytes)
	if err != nil {
		return err
	}
	return json.Unmarshal(body, out)
}

// getBytes 下载响应体，maxBytes 指定允许的最大字节数（索引远大于普通头像源，需单独放宽）。
func (f *actorAvatarFallback) getBytes(ctx context.Context, endpoint, referer string, maxBytes int) ([]byte, error) {
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, endpoint, nil)
	if err != nil {
		return nil, err
	}
	request.Header.Set("User-Agent", UserAgent)
	if referer != "" {
		request.Header.Set("Referer", referer)
	}
	request.Header.Set("Accept", "application/json")
	client := f.client
	if client == nil {
		client = http.DefaultClient
	}
	response, err := client.Do(request)
	if err != nil {
		return nil, err
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("头像源 HTTP %d", response.StatusCode)
	}
	body, err := io.ReadAll(io.LimitReader(response.Body, int64(maxBytes)+1))
	if err != nil {
		return nil, err
	}
	if len(body) > maxBytes {
		return nil, errors.New("头像源响应过大")
	}
	return body, nil
}

// gfriends：GitHub 头像库。旧版 index.json 已废弃（404），现用 Filetree.json：
//
//	{"Content": {"<分类>": {"<文件名>.jpg": "<实际文件名>.jpg?t=..."}}, ...}
//
// 候选名取文件名去掉扩展名，头像 URL 用 raw.githubusercontent.com 的
// Content/<分类>/<文件名>。同一演员常在多个分类重复出现（同一张脸），
// 按归一化名字去重后只保留一条，避免严格匹配阶段 hits!=1 被误判为歧义。
// 变量而非常量：便于测试注入本地 httptest 服务。
var gfriendsFiletreeURL = "https://raw.githubusercontent.com/gfriends/gfriends/master/Filetree.json"

func (f *actorAvatarFallback) gfriendsCandidates(ctx context.Context, target string) ([]actorAvatarCandidate, error) {
	content, err := f.loadGfriendsIndex(ctx)
	if err != nil {
		return nil, err
	}
	return parseGfriendsFiletree(content), nil
}

// gfriendsIndex 是落盘缓存的原始结构，保留 Content 树以便复用 parseGfriendsFiletree。
type gfriendsIndex struct {
	Content map[string]map[string]json.RawMessage `json:"Content"`
}

// loadGfriendsIndex 加载 gfriends 索引，三级策略：
//  1. 磁盘缓存未过期（TTL 内）→ 直接用，零网络；
//  2. 缓存缺失/过期 → 用独立上下文（gfriendsIndexTimeout，不受 provider 5s / round 限制）下载并原子落盘；
//  3. 下载失败但有旧缓存（哪怕过期）→ 降级用旧缓存，总比头像空白强。
//
// 手机弱网下 6.5MB 索引常常下载超过 5s，这是此前头像偶发空白的根因；
// 索引一次缓存 7 天，后续查头像全部命中本地，不再每次全量下载。
func (f *actorAvatarFallback) loadGfriendsIndex(ctx context.Context) (map[string]map[string]json.RawMessage, error) {
	cachePath := filepath.Join(f.directory, gfriendsIndexCacheName)

	// 1) 新鲜缓存：零网络，最快路径。
	if body, err := os.ReadFile(cachePath); err == nil {
		info, statErr := os.Stat(cachePath)
		if statErr == nil && time.Since(info.ModTime()) < gfriendsIndexTTL {
			var cached gfriendsIndex
			if json.Unmarshal(body, &cached) == nil && len(cached.Content) > 0 {
				return cached.Content, nil
			}
		}
	}

	// 2) 冷缓存/过期：用索引专用超时下载。调用方 tryProvider 已为 gfriends 放宽到
	//    gfriendsIndexTimeout+头像预算，这里再单独约束索引下载本身不超过 gfriendsIndexTimeout。
	downloadCtx, cancel := context.WithTimeout(ctx, gfriendsIndexTimeout)
	defer cancel()
	var fresh gfriendsIndex
	body, err := f.getBytes(downloadCtx, gfriendsFiletreeURL, "https://github.com/", gfriendsIndexMaxBytes)
	if err == nil && json.Unmarshal(body, &fresh) == nil && len(fresh.Content) > 0 {
		// 原子落盘；缓存写失败不影响本次返回。
		_ = writeNativeCacheFile(cachePath, body)
		return fresh.Content, nil
	}

	// 3) 下载失败：过期缓存兜底（哪怕已过 TTL）。
	if body, readErr := os.ReadFile(cachePath); readErr == nil {
		var stale gfriendsIndex
		if json.Unmarshal(body, &stale) == nil && len(stale.Content) > 0 {
			return stale.Content, nil
		}
	}
	if err != nil {
		return nil, err
	}
	return nil, errors.New("gfriends 索引为空或解析失败")
}

// parseGfriendsFiletree 把 Content 树转成候选并按归一化名字去重。
// 分类名与文件名均排序，保证同一演员每次取到同一分类（缓存稳定 + 结果可复现）。
func parseGfriendsFiletree(content map[string]map[string]json.RawMessage) []actorAvatarCandidate {
	categories := make([]string, 0, len(content))
	for category := range content {
		categories = append(categories, category)
	}
	sort.Strings(categories)
	seen := map[string]bool{}
	out := make([]actorAvatarCandidate, 0, 256)
	for _, category := range categories {
		files := content[category]
		filenames := make([]string, 0, len(files))
		for filename := range files {
			filenames = append(filenames, filename)
		}
		sort.Strings(filenames)
		for _, filename := range filenames {
			name := strings.TrimSuffix(filename, filepath.Ext(filename))
			if name == "" {
				continue
			}
			normalized := avatarNormalize(name)
			if seen[normalized] {
				continue
			}
			seen[normalized] = true
			addr := "https://raw.githubusercontent.com/gfriends/gfriends/master/Content/" +
				url.PathEscape(category) + "/" + url.PathEscape(filename)
			out = append(out, actorAvatarCandidate{Name: name, URL: addr})
		}
	}
	return out
}

// wikipedia：维基百科 pageimages 缩略图。
func (f *actorAvatarFallback) wikipediaCandidates(ctx context.Context, target string) ([]actorAvatarCandidate, error) {
	endpoint := "https://zh.wikipedia.org/w/api.php?" + url.Values{
		"action":       {"query"},
		"format":       {"json"},
		"prop":         {"pageimages"},
		"piprop":       {"thumbnail"},
		"pithumbsize":  {"320"},
		"titles":       {target},
		"redirects":    {"1"},
	}.Encode()
	var payload struct {
		Query struct {
			Pages map[string]struct {
				Title     string `json:"title"`
				Thumbnail struct {
					Source string `json:"source"`
				} `json:"thumbnail"`
			} `json:"pages"`
		} `json:"query"`
	}
	if err := f.getJSON(ctx, endpoint, "https://zh.wikipedia.org/", &payload); err != nil {
		return nil, err
	}
	var out []actorAvatarCandidate
	for _, page := range payload.Query.Pages {
		if page.Thumbnail.Source != "" {
			out = append(out, actorAvatarCandidate{Name: page.Title, URL: page.Thumbnail.Source})
		}
	}
	return out, nil
}

// theporndb：按名字搜索演员，需要 Bearer Token。
func (f *actorAvatarFallback) porndbCandidates(ctx context.Context, target, token string) ([]actorAvatarCandidate, error) {
	if token == "" {
		return nil, errors.New("未配置 ThePornDB Token")
	}
	endpoint := "https://api.theporndb.net/people?" + url.Values{"name": {target}}.Encode()
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, endpoint, nil)
	if err != nil {
		return nil, err
	}
	request.Header.Set("Authorization", "Bearer "+token)
	request.Header.Set("User-Agent", UserAgent)
	request.Header.Set("Accept", "application/json")
	client := f.client
	if client == nil {
		client = http.DefaultClient
	}
	response, err := client.Do(request)
	if err != nil {
		return nil, err
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("ThePornDB HTTP %d", response.StatusCode)
	}
	var rows []struct {
		Name  string `json:"name"`
		Image string `json:"image"`
	}
	if err := json.NewDecoder(io.LimitReader(response.Body, avatarFallbackMaxBytes)).Decode(&rows); err != nil {
		return nil, err
	}
	var out []actorAvatarCandidate
	for _, row := range rows {
		if row.Image != "" {
			out = append(out, actorAvatarCandidate{Name: row.Name, URL: row.Image})
		}
	}
	return out, nil
}

// tmdb：按名字搜索人物，需要 API Key。
func (f *actorAvatarFallback) tmdbCandidates(ctx context.Context, target, apiKey string) ([]actorAvatarCandidate, error) {
	if apiKey == "" {
		return nil, errors.New("未配置 TMDB API Key")
	}
	endpoint := "https://api.themoviedb.org/3/search/person?" + url.Values{
		"api_key": {apiKey},
		"query":   {target},
	}.Encode()
	var payload struct {
		Results []struct {
			Name        string `json:"name"`
			ProfilePath string `json:"profile_path"`
		} `json:"results"`
	}
	if err := f.getJSON(ctx, endpoint, "https://www.themoviedb.org/", &payload); err != nil {
		return nil, err
	}
	var out []actorAvatarCandidate
	for _, row := range payload.Results {
		if row.ProfilePath != "" {
			out = append(out, actorAvatarCandidate{
				Name: row.Name,
				URL:  "https://image.tmdb.org/t/p/w342" + row.ProfilePath,
			})
		}
	}
	return out, nil
}

func (f *actorAvatarFallback) download(ctx context.Context, address, provider string) ([]byte, error) {
	parsed, err := url.Parse(address)
	if err != nil || (parsed.Scheme != "https" && parsed.Scheme != "http") || parsed.Hostname() == "" {
		return nil, errors.New("头像地址无效")
	}
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, address, nil)
	if err != nil {
		return nil, err
	}
	request.Header.Set("User-Agent", UserAgent)
	request.Header.Set("Referer", f.referer(provider))
	request.Header.Set("Accept", "image/webp,image/jpeg,image/png,image/gif,*/*;q=0.5")
	client := f.client
	if client == nil {
		client = http.DefaultClient
	}
	response, err := client.Do(request)
	if err != nil {
		return nil, err
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("头像下载 HTTP %d", response.StatusCode)
	}
	data, err := io.ReadAll(io.LimitReader(response.Body, avatarFallbackMaxBytes+1))
	if err != nil {
		return nil, err
	}
	if len(data) > avatarFallbackMaxBytes || !nativeIsCoverImage(data) {
		return nil, errors.New("头像不是有效图片")
	}
	return data, nil
}

func (f *actorAvatarFallback) referer(provider string) string {
	switch provider {
	case "gfriends":
		return "https://github.com/"
	case "wikipedia":
		return "https://zh.wikipedia.org/"
	case "theporndb":
		return "https://theporndb.net/"
	case "tmdb":
		return "https://www.themoviedb.org/"
	}
	return ""
}

// clear 清除所有外部头像回退缓存。
func (f *actorAvatarFallback) clear() error {
	entries, err := os.ReadDir(f.directory)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil
		}
		return err
	}
	for _, entry := range entries {
		if !entry.IsDir() {
			_ = os.Remove(filepath.Join(f.directory, entry.Name()))
		}
	}
	return nil
}
