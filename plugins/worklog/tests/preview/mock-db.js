// 模擬 artifact runtime 的 db：collection(name).onSnapshot 與 doc(path).onSnapshot，資料取自 window.FIXTURE。
// window.emitFixture(name) 用目前的 FIXTURE 重送一次快照，模擬 session 寫入。
(function () {
  const subs = {};
  const snap = (name) => {
    const v = window.FIXTURE[name];
    return Array.isArray(v) ? { docs: v.map((r) => ({ id: r.id, data: () => r })) } : { exists: !!v, data: () => v };
  };
  const sub = (name) => ({ onSnapshot: (cb) => { (subs[name] = subs[name] || []).push(cb); cb(snap(name)); return () => {}; } });
  window.emitFixture = (name) => (subs[name] || []).forEach((cb) => cb(snap(name)));
  window.claude = { use: async (cap) => cap !== "db" ? null : { collection: sub, doc: sub } };
})();
