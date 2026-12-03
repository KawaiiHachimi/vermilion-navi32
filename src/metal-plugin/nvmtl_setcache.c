// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
/* Our code (Vermilion, RX 7900 XT), included by nvmtl_vk.c at this exact place (one translation unit with the plugin;
   definitions keep their order): descriptor-set helpers of nvmtl_snapshot_set_c: the content cache (NVMTL_SETCACHE,
   refuted) and the pipeline-read fast-path gate (NVMTL_FASTGATE, shipped in nvrm610.conf). */
// Drag lag (NVMTL_SETCACHE=1): sets made earlier in this command buffer, keyed by what they hold. Core Animation alternates
// between a few samplers, textures and pipelines; a set with the same contents for every binding the pipeline reads is
// bound again instead of written anew. Sets and the bind table live until the command buffer retires, together.
static int nvmtl_setcache_on(void)
{
    static int on = -1;
    if (on < 0) { const char *e = getenv("NVMTL_SETCACHE"); on = e && *e == '1' && !nvmtl_dynbuf();
        nvlog("vk: descriptor set content cache %s (NVMTL_SETCACHE=%s)", on ? "ON" : "off", e ? e : "unset"); }
    return on;
}
// WP5 (NVMTL_FASTGATE=1): the buffer-only fast path also takes a draw whose changed bindings this pipeline does not read
// (or the last set does not cover as storage); they leave the set's coverage. With bindless textures every texture
// change used to force a new set. Off when DYNBUF or SETCACHE is on.
static int nvmtl_fastgate_on(void)
{
    static int on = -1;
    if (on < 0) { const char *e = getenv("NVMTL_FASTGATE"); on = e && e[0] == '1' && !nvmtl_dynbuf() && !nvmtl_setcache_on();
                  nvlog("descriptor fast-path gate by pipeline reads %s (NVMTL_FASTGATE)", on ? "ON" : "off"); }
    return on;
}
// A cached set that holds the current contents of every binding in pm; *match gets the bindings of that set that still
// hold the current contents (its coverage from now on).
static const struct nvmtl_setkey *nvmtl_setcache_find(const nvmtl_bindtable *t, uint32_t which, const uint64_t *pm, const uint64_t *tb,
                                                      uint64_t match[4])
{
    for (uint32_t e = 0; e < t->nkey[which] && e < NVMTL_SETCACHE_N; e++) {
        const struct nvmtl_setkey *k = &t->key[which][e];
        int ok = 1;
        for (int w = 0; w < 4 && ok; w++) ok = !(pm[w] & ~k->m[w]) && k->tb[w] == tb[w];
        if (!ok) continue;
        uint64_t mm[4] = { 0, 0, 0, 0 };
        for (uint32_t j = 0; j < k->n; j++) {
            const nvmtl_slot *sl = &t->s[which][k->slot[j]];
            if (sl->kind == k->kind[j] && sl->h == k->h[j] && sl->off == k->off[j]) mm[k->slot[j] >> 6] |= 1ull << (k->slot[j] & 63);
        }
        if (k->m[NVMTL_ADDRESS_BINDING >> 6] >> (NVMTL_ADDRESS_BINDING & 63) & 1) mm[NVMTL_ADDRESS_BINDING >> 6] |= 1ull << (NVMTL_ADDRESS_BINDING & 63);
        for (int w = 0; w < 4 && ok; w++) ok = !(pm[w] & ~mm[w]);
        if (!ok) continue;
        memcpy(match, mm, sizeof mm);
        return k;
    }
    return NULL;
}
static void nvmtl_setcache_note(nvmtl_bindtable *t, uint32_t which, VkDescriptorSet set, unsigned idx, const uint64_t *m,
                                const uint64_t *tb, uint32_t dyn, void *tab)
{
    uint32_t n = 0;
    for (int k = 0; k < 4; k++) n += (uint32_t)__builtin_popcountll(m[k]);
    if (n > NVMTL_SETKEY_SLOTS) return;
    struct nvmtl_setkey *k = &t->key[which][t->nkey[which] % NVMTL_SETCACHE_N];
    t->nkey[which]++;
    k->set = set; k->idx = idx; k->dyn = dyn; k->tab = tab; k->n = 0;
    memcpy(k->m, m, sizeof k->m); memcpy(k->tb, tb, sizeof k->tb);
    for (int w = 0; w < 4; w++)
        for (uint64_t b = m[w]; b; b &= b - 1) {
            const uint32_t i = (uint32_t)w * 64 + (uint32_t)__builtin_ctzll(b);
            if (i == NVMTL_ADDRESS_BINDING) continue;
            const nvmtl_slot *sl = &t->s[which][i];
            k->slot[k->n] = (uint16_t)i; k->kind[k->n] = sl->kind; k->h[k->n] = sl->h; k->off[k->n] = sl->off; k->n++;
        }
}

// A serial compute pass can return to a prior texture or buffer binding pattern.
// The command buffer already owns the immutable sets until retirement. Record
// only small patterns and keep the address table's dynamic offset out of the key.
static int nvmtl_compute_set_key_init(nvmtl_compute_set_key *key, const nvmtl_bindtable *t, uint32_t hi,
                                      const uint64_t mask[4], const uint64_t texel[4])
{
    if (hi > NVMTL_COMPUTE_SET_BINDINGS) return 0;
    memset(key, 0, sizeof *key);
    memcpy(key->mask, mask, sizeof key->mask);
    memcpy(key->texel, texel, sizeof key->texel);
    key->storage_count = hi;
    unsigned n = 0;
    for (unsigned word = 0; word < 4; word++) {
        for (uint64_t bits = mask[word]; bits; bits &= bits - 1) {
            const unsigned binding = word * 64 + (unsigned)__builtin_ctzll(bits);
            if (binding >= NVMTL_ADDRESS_BINDING) break;
            if (n == NVMTL_COMPUTE_SET_BINDINGS - hi) return 0;
            const nvmtl_slot *slot = &t->s[0][binding];
            key->bindings[n++] = (nvmtl_compute_set_binding){ slot->h, slot->off, slot->kind };
        }
    }
    for (uint32_t j = 0; j < hi; j++) {
        const nvmtl_slot *slot = &t->s[0][NVMTL_STEX_BASE + j];
        key->bindings[n++] = (nvmtl_compute_set_binding){ slot->h, slot->off, slot->kind };
    }
    return 1;
}
static VkDescriptorSet nvmtl_compute_set_take(nvk_cmdbuf *c, const nvmtl_bindtable *t,
                                             const nvmtl_compute_set_key *key, unsigned *index)
{
    const int table = NVMTL_E78_HAS(key->mask, NVMTL_ADDRESS_BINDING);
    const nvmtl_address_page *page = c->address_pages;
    if (table && (!page || c->address_count % NVMTL_TABLES_PER_PAGE == 0)) return VK_NULL_HANDLE;
    void *address = table ? page->buffer.buf : NULL;
    for (unsigned slot = 0; slot < NVMTL_COMPUTE_SET_CACHE; slot++) {
        const nvmtl_compute_set_cache *entry = &t->compute_sets[slot];
        if (!entry->set || entry->address_page != address || entry->index >= c->nsets ||
            (VkDescriptorSet)c->sets[entry->index].set != entry->set || memcmp(&entry->key, key, sizeof *key))
            continue;
        VkDescriptorBufferInfo ai;
        if (table && (nvmtl_address_snapshot(c, 0, &ai) || (void *)ai.buffer != address)) return VK_NULL_HANDLE;
        c->dyn_out[0] = table ? (uint32_t)ai.offset : 0;
        c->tab_out[0] = address;
        *index = entry->index;
        return entry->set;
    }
    return VK_NULL_HANDLE;
}
