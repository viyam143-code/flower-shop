/* Connects the shop app to its Supabase project. Both values below are public by design;
   what each person may see or change is enforced by the rules in supabase/setup.sql. */
(() => {
  const URL_ = window.FLOWER_URL || 'https://kypmxgcowfchkuqvogki.supabase.co', KEY = window.FLOWER_KEY || 'sb_publishable_H8jl3dpSQQOLDx9s7lbjTA_zLuJktD9';
  if (window.claude?.use || location.protocol === 'file:' || !window.supabase) return;
  const recovering = /type=recovery/.test(location.hash);
  const staff = supabase.createClient(URL_, KEY, { auth: { storageKey: 'flower-staff', persistSession: true, autoRefreshToken: true, detectSessionInUrl: recovering } });
  // Customers always use a client with no login, even on a device where staff are signed in.
  const guest = supabase.createClient(URL_, KEY, { auth: { storageKey: 'flower-guest', persistSession: false, autoRefreshToken: false, detectSessionInUrl: false } });
  const fail = e => { const m = String(e?.message || e), c = /^(price_changed|sold_out|closed|pay_off|busy|exists|bad_request|no_slip|not_added)$/.exec(m)?.[1]; const x = Error(m); x.code = c || (/fetch|network|load failed/i.test(m) ? 'offline' : e?.code || 'failed'); return x };
  const rpc = async (cl, fn, a) => { const { data, error } = await cl.rpc(fn, a); if (error) throw fail(error); return data };

  /* Staff data: same small interface the app already uses, backed by the docs table. */
  const COLS = ['products', 'sales', 'expenses', 'closings', 'shop', 'members', 'tasks', 'orders'], rows = {}, subs = {};
  let chan = null, joined = false, watching = false;
  const order = m => [...m.entries()].sort((a, b) => (b[1].ts || 0) - (a[1].ts || 0));
  const fire = c => { if (rows[c] && subs[c]) subs[c].ok({ docs: order(rows[c]).filter(([, d]) => d.status !== 'draft').map(([id, d]) => ({ id, data: () => d })), metadata: { fromCache: false } }) };
  const put = (c, id, data) => { if (!rows[c]) return; data ? rows[c].set(id, data) : rows[c].delete(id); fire(c) };
  async function load(c) {
    if (c === 'team') { const { data, error } = await staff.from('staff').select('id,name,role,created'); if (error) throw fail(error); rows.team = new Map(data.map(({ id, ...r }) => [id, r])) }
    else { const { data, error } = await staff.from('docs').select('id,data').eq('c', c).order('ts', { ascending: false, nullsFirst: false }).limit(c === 'orders' ? 500 : 1000); if (error) throw fail(error); rows[c] = new Map(data.map(r => [r.id, r.data])) }
    fire(c);
  }
  const reload = () => Promise.allSettled(Object.keys(subs).map(load));
  function watch() {
    if (watching) return; watching = true;
    chan = staff.channel('shop')
      .on('postgres_changes', { event: '*', schema: 'public', table: 'docs' }, p => { const r = p.eventType === 'DELETE' ? p.old : p.new; if (COLS.includes(r?.c)) put(r.c, r.id, p.eventType === 'DELETE' ? null : r.data) })
      .on('postgres_changes', { event: '*', schema: 'public', table: 'staff' }, () => subs.team && load('team').catch(() => {}))
      .subscribe(s => { const now = s === 'SUBSCRIBED'; if (now && !joined) reload(); joined = now });
    // Live updates can drop on weak Wi-Fi, so also check regularly: often while disconnected, rarely otherwise.
    let last = Date.now();
    setInterval(() => { if (Date.now() - last >= (joined ? 60000 : 6000)) { last = Date.now(); reload() } }, 2000);
    document.addEventListener('visibilitychange', () => { if (!document.hidden) reload() }); addEventListener('online', reload);
  }
  const db = { collection: c => ({
    orderBy() { return this }, limit() { return this },
    onSnapshot(ok) { subs[c] = { ok }; const go = () => load(c).catch(() => setTimeout(go, 4000)); go(); watch() },
    doc: id => ({
      async set(d) { const r = await rpc(staff, 'doc_set', { p_c: c, p_id: id, p_data: d }); put(c, id, r); return r },
      async update(d) { const r = await rpc(staff, 'doc_merge', { p_c: c, p_id: id, p_patch: d }); put(c, id, r); return r },
      async delete() { const { data, error } = await staff.from('docs').delete().eq('c', c).eq('id', id).select('id'); if (error || !data.length) throw fail(error || 'not deleted'); put(c, id, null) } }) }) };

  const signed = {}, home = location.origin + location.pathname;
  window.shopWeb = {
    home, recovering, db,
    async me() { const { data: { session } } = await staff.auth.getSession(); if (!session) return null; const { data, error } = await staff.from('staff').select('id,name,role').eq('id', session.user.id).maybeSingle(); if (error) throw fail(error); return data || { id: session.user.id, role: 'new', name: session.user.user_metadata?.name || '' } },
    async signIn(email, password) { const { error } = await staff.auth.signInWithPassword({ email, password }); if (error) throw fail(error) },
    async signUp(name, email, password) { const { data, error } = await staff.auth.signUp({ email, password, options: { data: { name }, emailRedirectTo: home + '#staff' } }); if (error) throw fail(error); return !!data.session },
    join: (name, code) => rpc(staff, 'staff_join', { p_name: name, p_code: code || '' }),
    async signOut() { await staff.auth.signOut({ scope: 'local' }).catch(() => {}) },
    async forgot(email) { const { error } = await staff.auth.resetPasswordForEmail(email, { redirectTo: home }); if (error) throw fail(error) },
    async newPassword(password) { const { error } = await staff.auth.updateUser({ password }); if (error) throw fail(error) },
    async setRole(id, role) { const { data, error } = await staff.from('staff').update({ role }).eq('id', id).select('id'); if (error || !data.length) throw fail(error || 'not saved'); await load('team') },
    async removeStaff(id) { const { data, error } = await staff.from('staff').delete().eq('id', id).select('id'); if (error || !data.length) throw fail(error || 'not removed'); await load('team') },
    photo: v => /^[\w-]{8,64}$/.test(v || '') ? `${URL_}/storage/v1/object/public/photos/${v}` : '',
    assets: { async upload(blob) { const id = crypto.randomUUID(), { error } = await staff.storage.from('photos').upload(id, blob, { contentType: 'image/jpeg', cacheControl: '31536000' }); if (error) throw fail(error); return { id } } },
    slip(path, done) { const s = signed[path]; if (s?.url && s.until > Date.now()) return s.url; if (!s || s.until < Date.now()) { signed[path] = { until: Date.now() + 20000 }; staff.storage.from('slips').createSignedUrl(path, 3600).then(({ data }) => { if (data?.signedUrl) { signed[path] = { url: data.signedUrl, until: Date.now() + 3300000 }; done() } }, () => {}) } return '' },
    state: ids => rpc(guest, 'kiosk_state', { p_orders: ids }),
    order: p => rpc(guest, 'kiosk_order', { p }),
    async sendSlip(id, blob) { const path = `${id}/${crypto.randomUUID()}`, { error } = await guest.storage.from('slips').upload(path, blob, { contentType: 'image/jpeg' }); if (error) throw fail(error); return rpc(guest, 'kiosk_slip', { p_id: id, p_slip: path }) },
    find: tel => rpc(guest, 'club_find', { p_tel: tel }), joinClub: (name, tel) => rpc(guest, 'club_join', { p_name: name, p_tel: tel }), addMember: (id, m) => rpc(guest, 'kiosk_member', { p_id: id, p_member: m })
  };
})();
