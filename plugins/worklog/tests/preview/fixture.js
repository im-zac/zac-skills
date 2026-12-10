// 預覽用的測試資料。暫存區從空的開始。
(function () {
  try { localStorage.removeItem("worklog-tray"); } catch (e) {}
  // headless Chrome 的剪貼簿要等權限，回應時間不固定；換成立刻成功的假剪貼簿，檢查才穩定。
  try { Object.defineProperty(navigator, "clipboard", { value: { writeText: () => Promise.resolve() }, configurable: true }); } catch (e) {}
  const ago = (min) => new Date(Date.now() - min * 60000).toISOString();
  const opt = (key, label, recommended) => ({ key, label, detail: label + " 的說明", recommended: !!recommended });
  window.FIXTURE = {
    "meta/session": { title: "預覽", session: "preview", focus: "測試回答暫存區", areas: [{ key: "work", label: "工作" }], updatedAt: ago(1) },
    items: [{ id: "tray", area: "work", title: "回答暫存區", status: "active", statusText: "測試中", tasks: [{ t: "加按鈕", done: true }, { t: "測試", done: "now" }], updatedAt: ago(1) }],
    decisions: [
      { id: "D-001", status: "open", title: "第一張", question: "要 A 還是 B？", options: [opt("A", "選 A", true), opt("B", "選 B")], openedAt: ago(5 * 1440 + 30), updatedAt: ago(5) },
      { id: "D-002", status: "open", title: "第二張", question: "要 A 還是 B？", options: [opt("A", "選 A"), opt("B", "選 B", true)], updatedAt: ago(4) },
      { id: "D-003", status: "answered", title: "已答", question: "舊題", answer: "A：照做", options: [opt("A", "選 A")], updatedAt: ago(30) }
    ],
    log: [{ id: "20261210000000-01", at: ago(10), text: "開始", kind: "start" }]
  };
})();
