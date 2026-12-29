// Shared by the admin panel and Lovelace. Never execute dashboard templates.
class FusionDevices extends HTMLElement {
  constructor() {
    super();
    this.attachShadow({mode: "open"});
    this.serial = 0;
    this.selection = new Set();
    this.expanded = new Set();
  }
  setConfig() {}
  getCardSize() { return 5; }
  set hass(value) {
    const reset = value?.user?.id !== this.ha?.user?.id ||
      value?.user?.is_admin !== this.ha?.user?.is_admin;
    this.ha = value;
    if (reset) {
      this.edit = false;
      this.selection.clear();
      this.expanded.clear();
      this.data = null;
      this.shadowRoot.replaceChildren();
      if (this.isConnected) this.refresh();
    } else this.live();
  }
  connectedCallback() {
    this.refresh();
    this.tick = setInterval(() => { if (!document.hidden) this.refresh(); }, 30000);
  }
  disconnectedCallback() { ++this.serial; clearInterval(this.tick); }
  live() {
    for (const label of this.shadowRoot.querySelectorAll("[data-entity]")) {
      const state = this.ha?.states[label.dataset.entity];
      label.textContent = state ? this.ha.formatEntityState(state) : "—";
    }
  }
  async refresh() {
    const key = ++this.serial;
    if (!this.ha?.user) return;
    try {
      const path = this.ha.user.is_admin ? "homekit_fusion/shared" : "homekit_fusion/shared/cards";
      const data = await this.ha.callApi("GET", path);
      if (key !== this.serial || !this.isConnected) return;
      if (data.revision !== this.data?.revision) {
        this.selection.clear();
        this.data = data;
        this.render();
      }
      this.live();
    } catch {
      if (key === this.serial) {
        this.data = null;
        this.shadowRoot.textContent = "暂时无法读取设备组合";
      }
    }
  }
  render() {
    const root = this.shadowRoot;
    root.replaceChildren();
    const make = (parent, tag, text) => {
      const node = document.createElement(tag);
      if (text) node.textContent = text;
      parent.append(node);
      return node;
    };
    make(root, "style", `
      :host{display:block;max-width:980px;margin:18px auto;color:var(--primary-text-color);text-align:left}
      section{display:grid;gap:12px;grid-template-columns:repeat(auto-fit,minmax(min(255px,100%),1fr))}
      article{background:var(--card-background-color);border:1px solid var(--divider-color);border-radius:18px;padding:14px}
      h3{font-size:17px;margin:0 0 8px}small{opacity:.72}button,input,select{font:inherit;color:inherit}
      button,select,input[type=text]{border:0;border-radius:10px;padding:9px;background:var(--secondary-background-color)}
      button{cursor:pointer}label,footer{display:flex;align-items:center;gap:6px;margin-top:6px}
      label button{flex:1;display:flex;justify-content:space-between;gap:8px;text-align:left;overflow-wrap:anywhere}
      strong{white-space:nowrap;color:var(--primary-color)}footer{flex-wrap:wrap}input{max-width:100%}
      header{display:flex;align-items:start;justify-content:space-between;gap:8px}
      details summary{cursor:pointer;padding:8px 0;color:var(--secondary-text-color)}
    `);
    const groups = new Map();
    for (const [id, row] of Object.entries(this.data.entities)) {
      if (!this.ha.states[id] || (row.hidden && !this.edit)) continue;
      if (!groups.has(row.group)) groups.set(row.group, []);
      groups.get(row.group).push([id, row]);
    }
    const heading = make(root, "footer");
    make(heading, "h3", "设备组合");
    if (this.ha.user.is_admin) {
      make(heading, "button", this.edit ? "完成" : "编辑").onclick = () => {
        this.edit = !this.edit;
        this.selection.clear();
        this.render();
      };
    }
    const grid = make(root, "section");
    for (const [groupId, group] of groups) {
      const card = make(grid, "article");
      const header = make(card, "header");
      const title = make(header, "div");
      make(title, "h3", group[0][1].name);
      make(title, "small", [...new Set(group.map(([,r]) => r.area).filter(Boolean))].join(" · "));
      const names = {power: "实时功率", energy: "累计电量", temperature: "温度", humidity: "湿度"};
      const open = id => this.dispatchEvent(new CustomEvent("hass-more-info",
        {detail: {entityId: id}, bubbles: true, composed: true}));
      const primary = group.filter(([id]) => /^(light|climate|switch)\./.test(id));
      const main = primary.length === 1 ? primary[0][0] : null;
      if (!this.edit && main) {
        const controls = make(header, "button", "详情");
        controls.setAttribute("aria-label", `${group[0][1].name}详情`);
        controls.onclick = () => open(main);
      }
      const rank = id => {
        const kind = this.ha.states[id].attributes.device_class;
        return id === main ? 0 : kind && Object.hasOwn(names, kind) ? 1 : 2;
      };
      const ordered = [...group].sort(([a], [b]) => rank(a) - rank(b));
      const overview = this.edit ? ordered : ordered.filter(([id]) =>
        id === main || Object.hasOwn(names, this.ha.states[id].attributes.device_class));
      const rest = this.edit ? [] : ordered.filter(([id]) => !overview.some(([shown]) => shown === id));
      const addRow = (parent, [id, row]) => {
        const line = make(parent, "label");
        if (this.edit) {
          const check = make(line, "input");
          check.type = "checkbox";
          check.onchange = () => check.checked ? this.selection.add(id) : this.selection.delete(id);
        }
        const attrs = this.ha.states[id].attributes;
        const btn = make(line, "button", (row.hidden ? "已隐藏 · " : "") +
          (!this.edit && Object.hasOwn(names, attrs.device_class) ? names[attrs.device_class]
            : attrs.friendly_name || id));
        btn.onclick = () => open(id);
        make(btn, "strong").dataset.entity = id;
      };
      for (const pair of overview) addRow(card, pair);
      if (rest.length) {
        if (!overview.length) addRow(card, rest.shift());
        if (rest.length) {
          const details = make(card, "details");
          details.open = this.expanded.has(groupId);
          make(details, "summary", `更多功能（${rest.length}）`);
          details.ontoggle = () => details.open ? this.expanded.add(groupId) : this.expanded.delete(groupId);
          for (const pair of rest) addRow(details, pair);
        }
      }
    }
    if (this.edit) {
      const toolbar = make(root, "footer");
      const operation = make(toolbar, "select");
      for (const [value, label] of Object.entries({group:"合并或改名",split:"拆分",reset:"恢复自动",hide:"隐藏",show:"显示"}))
        make(operation, "option", label).value = value;
      const name = make(toolbar, "input");
      name.type = "text";
      name.maxLength = 48;
      name.placeholder = "设备名称";
      const save = make(toolbar, "button", "保存");
      const status = make(root, "p");
      save.onclick = async () => {
        const action = operation.value;
        if (!this.ha?.user?.is_admin || !this.selection.size || (action === "group" && !name.value.trim())) {
          status.textContent = "请选择功能，合并时需填写名称";
          return;
        }
        const entities = Object.fromEntries([...this.selection].map(id => [id, this.data.entities[id].proof]));
        save.disabled = true;
        try {
          await this.ha.callApi("POST", "homekit_fusion/shared", {
            action, entities, name: action === "group" ? name.value.trim() : "", revision: this.data.revision
          });
          this.edit = false;
          this.selection.clear();
          await this.refresh();
        } catch {
          status.textContent = "请刷新核对设备。已发布配件需整组改名，拆分前先取消发布。";
        } finally { save.disabled = false; }
      };
    }
    this.live();
  }
}
if (!customElements.get("fusion-devices")) {
  customElements.define("fusion-devices", FusionDevices);
  (window.customCards ??= []).push({type: "fusion-devices", name: "Fusion 设备组合"});
}
