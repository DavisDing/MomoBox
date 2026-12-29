// The sidebar and Lovelace share the same card and theme. All actions open HA more-info.
export function make(parent, tag, text = "", className = "") {
  const node = document.createElement(tag);
  node.textContent = text;
  if (className) node.className = className;
  if (tag === "button") node.type = "button";
  parent.append(node);
  return node;
}

export function icon(parent, name) {
  const node = make(parent, "ha-icon");
  node.icon = "mdi:" + name;
  node.setAttribute("aria-hidden", "true");
  return node;
}

export function translator(hass) {
  return (zh, en) => hass?.language?.startsWith("zh") ? zh : en;
}

export const theme = `
  :host {
    --fusion-text: var(--primary-text-color);
    --fusion-muted: var(--secondary-text-color, var(--fusion-text));
    --fusion-surface: var(--card-background-color, var(--primary-background-color));
    --fusion-fill: var(--secondary-background-color, var(--fusion-surface));
    --fusion-line: var(--divider-color);
    --fusion-accent: var(--primary-color);
    display: block;
    color: var(--fusion-text);
    font: 400 1rem/1.45 -apple-system, BlinkMacSystemFont, system-ui, sans-serif;
    text-align: start;
  }
  *, *::before, *::after { box-sizing: border-box; }
  [hidden] { display: none !important; }
  h1, h2, h3, p, ul { margin: 0; }
  h1, h2, h3 { font-weight: 650; line-height: 1.14; letter-spacing: -.025em; overflow-wrap: anywhere; }
  h2 { font-size: 1.375rem; }
  h3 { font-size: 1.075rem; }
  .muted { color: var(--fusion-muted); }
  .surface { border: 1px solid var(--fusion-line); border-radius: 1.25rem; background: var(--fusion-surface); }
  .bar { display: flex; flex-wrap: wrap; align-items: center; gap: .625rem; }
  button, select, input { font: inherit; color: inherit; }
  button, select, input[type=text] {
    min-height: 44px; max-width: 100%; border: 1px solid var(--fusion-line);
    border-radius: .75rem; background: var(--fusion-fill); padding: .5rem .8rem;
  }
  button { cursor: pointer; overflow-wrap: anywhere; touch-action: manipulation; }
  button:disabled { cursor: default; opacity: .65; }
  button:active:not(:disabled), summary:active {
    background: color-mix(in srgb, var(--fusion-accent) 14%, var(--fusion-fill));
  }
  button:active:not(:disabled) { transform: scale(.985); }
  @media (hover: hover) {
    button:hover:not(:disabled) {
      background: color-mix(in srgb, var(--fusion-accent) 8%, var(--fusion-fill));
    }
  }
  :where(button, input, select, summary):focus-visible {
    outline: 2px solid var(--fusion-accent); outline-offset: 2px;
  }
  summary { min-height: 44px; align-content: center; cursor: pointer; border-radius: .5rem; }
  ha-icon { flex: none; --mdc-icon-size: 1.25rem; }
  @media (prefers-reduced-motion: reduce) {
    button:active:not(:disabled) { transform: none; }
  }
  @media (prefers-contrast: more) {
    :host { --fusion-line: currentColor; --fusion-muted: var(--fusion-text); }
  }
  @media (forced-colors: active) {
    :where(button, input, select, summary):focus-visible { outline-color: Highlight; }
  }
`;

const metricNames = {
  power: ["实时功率", "Power"], energy: ["累计电量", "Energy"],
  temperature: ["温度", "Temperature"], humidity: ["湿度", "Humidity"],
};
const modes = new Set(["select", "water_heater"]);
const deviceIcons = {
  light: "lightbulb-outline", climate: "thermostat", switch: "power-socket", fan: "fan",
  select: "tune-variant", water_heater: "kettle-outline", camera: "camera-outline",
  sensor: "chart-line", binary_sensor: "motion-sensor", media_player: "speaker",
};
const domain = id => id.split(".", 1)[0];

class FusionDevices extends HTMLElement {
  constructor() {
    super();
    this.attachShadow({ mode: "open" });
    this.serial = 0;
    this.session = 0;
    this.selection = new Set();
    this.expanded = new Set();
    this.room = "";
  }

  setConfig() {}
  getCardSize() { return 5; }

  set hass(value) {
    const reset = value?.user?.id !== this.ha?.user?.id ||
      value?.user?.is_admin !== this.ha?.user?.is_admin;
    const languageChanged = value?.language !== this.ha?.language;
    this.ha = value;
    if (reset) {
      ++this.session;
      ++this.serial;
      this.edit = false;
      this.saving = false;
      this.room = "";
      this.selection.clear();
      this.expanded.clear();
      this.data = null;
      this.error = false;
      this.render();
      if (this.isConnected) this.refresh();
    } else if (!this.saving && (languageChanged || (this.data && this.stateKeys !== this.visibleStateKeys()))) {
      this.render();
    } else {
      this.live();
    }
  }

  connectedCallback() {
    this.render();
    this.refresh();
    this.tick = setInterval(() => { if (!document.hidden) this.refresh(); }, 30000);
  }

  disconnectedCallback() {
    ++this.session;
    ++this.serial;
    this.saving = false;
    clearInterval(this.tick);
  }

  visibleStateKeys() {
    return Object.keys(this.data.entities).filter(id => this.ha?.states?.[id]).join(" ");
  }

  live() {
    for (const label of this.shadowRoot.querySelectorAll("[data-entity]")) {
      const state = this.ha?.states?.[label.dataset.entity];
      const value = state ? this.ha.formatEntityState(state) : "—";
      if (label.textContent !== value) label.textContent = value;
      label.classList.toggle("muted", !state || ["unavailable", "unknown"].includes(state.state));
    }
  }

  async refresh() {
    if (!this.ha?.user || this.saving) return;
    const key = ++this.serial;
    try {
      const path = this.ha.user.is_admin ? "homekit_fusion/shared" : "homekit_fusion/shared/cards";
      const data = await this.ha.callApi("GET", path);
      if (key !== this.serial || !this.isConnected) return;
      if (data.revision !== this.data?.revision) {
        this.selection.clear();
        this.data = data;
        this.error = false;
        this.render();
      } else {
        this.live();
      }
    } catch {
      if (key !== this.serial || !this.isConnected) return;
      this.selection.clear();
      this.data = null;
      this.error = true;
      this.render();
    }
  }

  open(id) {
    if (!this.data?.entities[id] || !this.ha?.states?.[id]) return;
    this.dispatchEvent(new CustomEvent("hass-more-info",
      { detail: { entityId: id }, bubbles: true, composed: true }));
  }

  render() {
    const root = this.shadowRoot;
    const focused = root.activeElement?.dataset.focus;
    const t = translator(this.ha);
    root.replaceChildren();
    if (!this.ha?.user) return;
    make(root, "style", theme + `
      :host { min-width: 0; }
      .heading { justify-content: space-between; margin-bottom: .875rem; }
      .heading p { font-size: .875rem; margin-top: .25rem; }
      .grid { display: grid; gap: .875rem; grid-template-columns: repeat(auto-fit, minmax(min(17rem, 100%), 1fr)); align-items: start; }
      article, .empty { padding: clamp(.875rem, 2.8vw, 1.25rem); min-width: 0; }
      .identity { display: flex; align-items: center; gap: .75rem; margin-bottom: .75rem; }
      .identity p { font-size: .8125rem; margin-top: .2rem; overflow-wrap: anywhere; }
      .symbol { display: grid; place-items: center; flex: none; width: 2.5rem; height: 2.5rem;
        border-radius: .875rem; background: var(--fusion-fill);
        background: color-mix(in srgb, var(--fusion-accent) 12%, var(--fusion-fill)); }
      .row { display: flex; align-items: stretch; border-top: 1px solid var(--fusion-line); }
      .row button { border: 0; flex: 1; min-width: 0; background: transparent; padding-inline: .375rem;
        display: flex; align-items: center; justify-content: space-between; gap: .5rem; text-align: start; }
      .row .label { flex: 1 1 50%; }
      .value { flex: 0 1 auto; font-weight: 650; font-variant-numeric: tabular-nums; text-align: end; }
      .check { flex: none; display: grid; place-items: center; min-width: 44px; cursor: pointer; }
      .check input { width: 1.15rem; height: 1.15rem; accent-color: var(--fusion-accent); }
      details { border-top: 1px solid var(--fusion-line); }
      summary { padding-inline: .375rem; color: var(--fusion-muted); font-size: .875rem; }
      .editor { margin-block: .75rem; padding: .75rem; }
      .editor p { flex-basis: 100%; font-size: .875rem; overflow-wrap: anywhere; }
      .empty button { margin-top: .5rem; }
    `);

    const heading = make(root, "header", "", "heading bar");
    const title = make(heading, "div");
    make(title, "h2", t("设备组合", "Devices"));
    if (!this.data) {
      const empty = make(root, "div", "", "surface empty");
      make(empty, "p", this.error ? t("暂时无法读取设备组合。", "Devices are unavailable.")
        : t("正在读取设备…", "Loading devices…")).setAttribute("role", "status");
      if (this.error) make(empty, "button", t("重试", "Retry")).onclick = event => {
        event.currentTarget.disabled = true;
        this.refresh();
      };
      return;
    }

    this.stateKeys = this.visibleStateKeys();
    const groups = new Map();
    for (const [id, row] of Object.entries(this.data.entities)) {
      if (!this.ha.states?.[id] || (row.hidden && !this.edit)) continue;
      if (!groups.has(row.group)) groups.set(row.group, []);
      groups.get(row.group).push([id, row]);
    }
    for (const id of this.selection) {
      if (!this.ha.states?.[id]) this.selection.delete(id);
    }

    const controls = make(heading, "div", "", "bar");
    const count = make(title, "p", "", "muted");
    const roomNames = new Set([...groups.values()].flatMap(group => group.map(([, row]) => row.area)));
    const areas = [...roomNames].filter(Boolean).sort((a, b) => a.localeCompare(b));
    if (!roomNames.has(this.room) || this.edit) this.room = "";
    if (areas.length && !this.edit) {
      const room = make(controls, "select");
      room.dataset.focus = "room";
      room.setAttribute("aria-label", t("按房间筛选", "Filter by room"));
      make(room, "option", t("全部房间", "All rooms")).value = "";
      for (const area of areas) make(room, "option", area).value = area;
      room.value = this.room;
      room.onchange = () => {
        this.room = room.value;
        applyRoom();
      };
    }
    if (this.ha.user.is_admin && (groups.size || this.edit)) {
      const edit = make(controls, "button", this.edit ? t("退出编辑", "Exit editing") : t("编辑", "Edit"));
      edit.dataset.focus = "edit";
      edit.disabled = this.saving;
      edit.onclick = () => {
        this.edit = !this.edit;
        this.selection.clear();
        this.render();
      };
    }

    if (this.edit) this.renderEditor(root, t);
    const grid = make(root, "div", "", "grid");
    const cards = [];
    for (const [groupId, group] of groups) {
      const card = make(grid, "article", "", "surface");
      const header = make(card, "header", "", "identity");
      const primary = group.filter(([id]) => ["light", "climate", "switch"].includes(domain(id)));
      const main = primary.length === 1 ? primary[0][0] : null;
      const badge = make(header, "span", "", "symbol");
      icon(badge, deviceIcons[domain(main || group[0][0])] || "devices");
      const identity = make(header, "div");
      const name = group[0][1].name;
      make(identity, "h3", name);
      const rooms = [...new Set(group.map(([, row]) => row.area).filter(Boolean))];
      if (rooms.length) make(identity, "p", rooms.join(" · "), "muted");
      cards.push({ card, rooms });

      const metric = id => this.ha.states[id].attributes.device_class;
      const overview = this.edit ? group : group.filter(([id]) =>
        id === main || modes.has(domain(id)) || Object.hasOwn(metricNames, metric(id)));
      const rest = this.edit ? [] : group.filter(pair => !overview.includes(pair));
      const addRow = (parent, [id, row]) => {
        const line = make(parent, "div", "", "row");
        const attrs = this.ha.states[id].attributes;
        const genericName = !this.edit && Object.hasOwn(metricNames, attrs.device_class)
          ? t(...metricNames[attrs.device_class]) : id;
        const fullName = attrs.friendly_name || genericName;
        const shortName = fullName.startsWith(name + " ") ? fullName.slice(name.length).trim() : fullName;
        const label = (row.hidden ? t("已隐藏 · ", "Hidden · ") : "") + shortName;
        if (this.edit) {
          const check = make(make(line, "label", "", "check"), "input");
          check.type = "checkbox";
          check.checked = this.selection.has(id);
          check.disabled = this.saving;
          check.dataset.focus = "check:" + id;
          check.setAttribute("aria-label", t(`选择 ${name} 的 ${label}`, `Select ${label} on ${name}`));
          check.onchange = () => {
            if (check.checked) this.selection.add(id);
            else this.selection.delete(id);
          };
        }
        const button = make(line, "button");
        button.dataset.focus = "entity:" + id;
        make(button, "span", label, "label");
        make(button, "span", "", "value").dataset.entity = id;
        icon(button, "chevron-right");
        button.onclick = () => this.open(id);
      };
      if (!overview.length && rest.length) overview.push(rest.shift());
      for (const pair of overview) addRow(card, pair);
      if (rest.length) {
        const details = make(card, "details");
        details.open = this.expanded.has(groupId);
        const summary = make(details, "summary", t(`更多详情（${rest.length}）`, `More details (${rest.length})`));
        summary.dataset.focus = "group:" + groupId;
        details.ontoggle = () => {
          if (!details.isConnected) return;
          if (details.open) this.expanded.add(groupId);
          else this.expanded.delete(groupId);
        };
        for (const pair of rest) addRow(details, pair);
      }
    }

    const applyRoom = () => {
      let visible = 0;
      for (const { card, rooms } of cards) {
        card.hidden = Boolean(this.room && !rooms.includes(this.room));
        if (!card.hidden) visible++;
      }
      count.textContent = t(`${visible} 台设备`, `${visible} ${visible === 1 ? "device" : "devices"}`);
    };
    applyRoom();
    if (!groups.size) make(grid, "p", t("没有可显示的设备。", "No devices to display."), "empty surface muted");
    if (focused) [...root.querySelectorAll("[data-focus]")].find(node => node.dataset.focus === focused)?.focus({ preventScroll: true });
    this.live();
  }

  renderEditor(root, t) {
    const toolbar = make(root, "div", "", "surface editor bar");
    const operation = make(toolbar, "select");
    operation.dataset.focus = "operation";
    operation.setAttribute("aria-label", t("组合操作", "Grouping action"));
    const actions = {
      group: ["合并或改名", "Combine or rename"], split: ["拆分", "Split"],
      reset: ["恢复自动", "Restore automatic grouping"], hide: ["隐藏", "Hide"], show: ["显示", "Show"],
    };
    for (const [key, label] of Object.entries(actions)) make(operation, "option", t(...label)).value = key;
    const name = make(toolbar, "input");
    name.type = "text";
    name.maxLength = 48;
    name.dataset.focus = "name";
    name.placeholder = t("设备名称", "Device name");
    name.setAttribute("aria-label", name.placeholder);
    operation.onchange = () => { name.hidden = operation.value !== "group"; };
    const save = make(toolbar, "button", t("保存", "Save"));
    save.dataset.focus = "save";
    const status = make(toolbar, "p", "", "muted");
    status.setAttribute("role", "status");
    save.onclick = async () => {
      const action = operation.value;
      if (this.saving || !this.ha?.user?.is_admin) return;
      if (!this.selection.size || (action === "group" && !name.value.trim())) {
        status.textContent = t("请选择功能，合并或改名时需填写名称。", "Select functions and enter a name to combine or rename.");
        return;
      }
      const session = this.session;
      const entities = Object.fromEntries([...this.selection].map(id => [id, this.data.entities[id].proof]));
      this.saving = true;
      ++this.serial;
      const editing = [...root.querySelectorAll("input, select, button[data-focus=edit], button[data-focus=save]")];
      for (const input of editing) input.disabled = true;
      status.textContent = t("正在保存…", "Saving…");
      let saved = false;
      try {
        await this.ha.callApi("POST", "homekit_fusion/shared", {
          action, entities, name: action === "group" ? name.value.trim() : "", revision: this.data.revision,
        });
        saved = true;
      } catch {
        status.textContent = t("保存未确认。请刷新核对设备。已发布配件需整组改名，拆分前先取消发布。",
          "Save not confirmed. Refresh to check. Rename published accessories as a group and unpublish them before splitting.");
      } finally {
        if (session === this.session) {
          this.saving = false;
          for (const input of editing) input.disabled = false;
        }
      }
      if (saved && session === this.session) {
        this.edit = false;
        this.selection.clear();
        this.render();
        root.querySelector('[data-focus="edit"]')?.focus({ preventScroll: true });
        await this.refresh();
      }
    };
  }
}

if (!customElements.get("fusion-devices")) {
  customElements.define("fusion-devices", FusionDevices);
  (window.customCards ??= []).push({ type: "fusion-devices", name: "Fusion 设备组合" });
}
