import "./cards.js";

class FusionPairing extends HTMLElement {
  constructor() {
    super();
    this.attachShadow({ mode: "open" });
    this.generation = 0;
    this.onVisibility = () => {
      if (document.hidden) this.hide();
    };
  }

  set hass(value) {
    const changed = this.ha?.user?.id !== value.user?.id;
    this.ha = value;
    const cards = this.shadowRoot.querySelector("fusion-devices");
    if (cards) cards.hass = value;
    if (changed || !value.user?.is_admin) this.hide();
  }

  connectedCallback() {
    document.addEventListener("visibilitychange", this.onVisibility);
    this.hide();
  }

  disconnectedCallback() {
    document.removeEventListener("visibilitychange", this.onVisibility);
    this.hide();
  }

  label(zh, en) {
    return this.ha?.language?.startsWith("zh") ? zh : en;
  }

  hide(message) {
    this.generation++;
    clearTimeout(this.timer);
    clearTimeout(this.expiry);
    this.shadowRoot.replaceChildren();
    if (!this.isConnected || !this.ha?.user?.is_admin) return;
    const box = document.createElement("section");
    box.style.cssText = "padding:32px;text-align:center;color:var(--primary-text-color)";
    const title = document.createElement("h2");
    title.textContent = "HomeKit Fusion";
    const text = document.createElement("p");
    text.textContent = message || this.label("请在私密环境中查看配对码。", "Only reveal the code in private.");
    const button = document.createElement("button");
    button.textContent = this.label("显示配对码（60 秒）", "Show code for 60 seconds");
    button.style.cssText = "padding:12px 20px;font:inherit;cursor:pointer";
    button.onclick = () => {
      button.disabled = true;
      this.expiry = setTimeout(() => this.hide(), 60000);
      this.load(this.generation, true, box, button);
    };
    box.append(title, text, button);
    this.shadowRoot.append(box);
    const section = document.createElement("section");
    section.style.cssText = "max-width:640px;margin:auto;text-align:left;overflow-wrap:anywhere";
    box.append(section);
    this.status(this.generation, section, button);
    const cards = document.createElement("fusion-devices");
    cards.hass = this.ha;
    box.append(cards);
  }

  async status(token, section, revealButton) {
    try {
      const info = await this.ha.callApi("GET", "homekit_fusion/status");
      if (token !== this.generation) return;
      if (info.paired) revealButton.hidden = true;
      const line = (tag, value) => {
        const element = document.createElement(tag);
        element.textContent = value;
        section.append(element);
        return element;
      };
      line("h3", info.blocked
        ? this.label("已暂停，请检查映射、冲突或存储", "Paused. Check mappings, conflicts and storage.")
        : this.label("已发布配件", "Published accessories"));
      line("p", info.paired ? this.label("已配对", "Paired") : this.label("未配对", "Unpaired"));
      for (const device of info.devices) {
        line("h4", device.name);
        for (const item of device.sources) {
          const marker = item.slot === "energy" ? "HA" : item.available ? "✓" : "⚠";
          line("div", marker + " · " + item.slot + " · " + (item.entity || "—"));
        }
      }
      const refresh = line("button", this.label("刷新", "Refresh"));
      refresh.onclick = () => this.hide();
      const save = line("button", this.label("导出映射（含设备名称）", "Export mappings with device names"));
      save.onclick = () => {
        const data = new Blob([JSON.stringify(info.backup, null, 2)], { type: "application/json" });
        const link = document.createElement("a");
        link.href = URL.createObjectURL(data);
        link.download = "fusion-mapping.json";
        link.click();
        setTimeout(() => URL.revokeObjectURL(link.href), 1000);
      };
      for (const control of [refresh, save]) {
        control.style.cssText = "margin:16px 8px 0 0;padding:10px;font:inherit;cursor:pointer";
      }
    } catch {
      if (token === this.generation) section.textContent = this.label("状态不可用", "Status unavailable");
    }
  }

  async load(token, reveal, box, button) {
    try {
      const info = await this.ha.callApi("POST", "homekit_fusion/pairing", { reveal });
      if (token !== this.generation) return;
      if (info.paired) {
        this.hide(this.label("已配对", "Paired"));
        this.shadowRoot.querySelector("button")?.remove();
        return;
      }
      if (reveal) {
        const image = document.createElement("img");
        image.alt = "HomeKit QR";
        image.style.cssText = "max-width:100%;display:block;margin:20px auto";
        image.src = "data:image/svg+xml;base64," + info.qr;
        const code = document.createElement("h2");
        code.textContent = info.pin;
        button.textContent = this.label("隐藏", "Hide");
        button.disabled = false;
        button.onclick = () => this.hide();
        box.append(image, code);
      }
      this.timer = setTimeout(() => this.load(token, false, box, button), 1500);
    } catch {
      if (token === this.generation) this.hide(this.label("暂时无法配对", "Pairing unavailable"));
    }
  }
}
if (!customElements.get("homekit-fusion")) {
  customElements.define("homekit-fusion", FusionPairing);
}
