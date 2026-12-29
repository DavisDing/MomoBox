import { icon, make, theme, translator } from "./cards.js";

class FusionPairing extends HTMLElement {
  constructor() {
    super();
    this.attachShadow({ mode: "open" });
    this.statusRequest = 0;
    this.codeRequest = 0;
    this.onVisibility = () => {
      if (document.hidden) this.closeCode();
    };
    this.onPageHide = () => this.closeCode();
  }

  set hass(value) {
    const changed = this.ha?.user?.id !== value?.user?.id ||
      this.ha?.user?.is_admin !== value?.user?.is_admin || this.ha?.language !== value?.language;
    this.ha = value;
    if (this.isConnected && changed) this.render();
    else if (this.cards) this.cards.hass = value;
  }

  connectedCallback() {
    document.addEventListener("visibilitychange", this.onVisibility);
    window.addEventListener("pagehide", this.onPageHide);
    this.render();
  }

  disconnectedCallback() {
    document.removeEventListener("visibilitychange", this.onVisibility);
    window.removeEventListener("pagehide", this.onPageHide);
    ++this.statusRequest;
    this.closeCode();
  }

  render() {
    ++this.statusRequest;
    this.closeCode();
    this.info = null;
    this.cards = null;
    this.reveal = this.secret = this.pairMessage = null;
    const root = this.shadowRoot;
    root.replaceChildren();
    if (!this.ha?.user?.is_admin) return;
    const t = translator(this.ha);

    make(root, "style", theme + `
      :host { min-height: 100%; background: var(--primary-background-color, var(--fusion-fill)); }
      .top { position: sticky; inset-block-start: 0; z-index: 1;
        border-bottom: 1px solid var(--fusion-line); background: var(--fusion-surface); }
      @supports (backdrop-filter: blur(16px)) {
        .top { background: color-mix(in srgb, var(--fusion-surface) 86%, transparent);
          backdrop-filter: blur(16px); }
      }
      @media (prefers-reduced-transparency: reduce), (prefers-contrast: more), (forced-colors: active) {
        .top { background: var(--fusion-surface); backdrop-filter: none; }
      }
      .shell { max-width: 74rem; margin-inline: auto; padding-inline: clamp(1rem, 4vw, 2.5rem); }
      .top .shell { display: flex; align-items: center; gap: .625rem; min-height: 3.5rem; font-weight: 650; }
      main { display: grid; gap: clamp(1.25rem, 4vw, 2rem); padding-block: clamp(1.5rem, 5vw, 3rem); }
      .intro { display: grid; gap: .5rem; }
      h1 { font-size: clamp(1.85rem, 5vw, 2.6rem); }
      .bridge { padding: clamp(1rem, 3.5vw, 1.5rem); display: grid; gap: .875rem; }
      .bridge-head { justify-content: space-between; }
      .bridge-label { display: flex; align-items: center; gap: .75rem; }
      .symbol { display: grid; place-items: center; width: 2.75rem; height: 2.75rem; flex: none;
        border-radius: 1rem; background: var(--fusion-fill);
        background: color-mix(in srgb, var(--fusion-accent) 14%, var(--fusion-fill)); }
      .summary { margin-top: .25rem; font-size: .875rem; }
      .pairing { border-top: 1px solid var(--fusion-line); padding-block-start: .875rem; }
      .pairing .bar { justify-content: space-between; }
      .pairing p { max-width: 44ch; }
      .reveal { font-weight: 650; background: var(--fusion-fill);
        background: color-mix(in srgb, var(--fusion-accent) 13%, var(--fusion-fill)); }
      .secret { display: grid; justify-items: center; gap: .5rem; max-width: 24rem; margin: .875rem auto 0;
        padding: 1rem; border-radius: 1rem; background: var(--fusion-fill); text-align: center; }
      .secret img { display: block; width: 10rem; max-width: 100%; height: auto; border-radius: .75rem; }
      .secret code { font-family: inherit; font-weight: 650; font-size: 1.375rem; font-variant-numeric: tabular-nums;
        letter-spacing: .08em; }
      .diagnostics { padding: .375rem clamp(1rem, 3.5vw, 1.5rem) .5rem; }
      .diagnostics .bar { margin-block: .5rem .625rem; }
      .publish-grid { list-style: none; padding: 0; margin: 0;
        display: grid; grid-template-columns: repeat(auto-fit, minmax(min(16rem, 100%), 1fr)); gap: .75rem; }
      .accessory { min-width: 0; padding: .875rem; border-radius: .875rem; background: var(--fusion-fill); }
      .source { padding-block: .5rem; border-top: 1px solid var(--fusion-line); overflow-wrap: anywhere; font-size: .875rem; }
      .source:first-of-type { margin-top: .5rem; }
    `);

    const top = make(root, "header", "", "top");
    const topRow = make(top, "div", "", "shell");
    make(topRow, "ha-menu-button");
    make(topRow, "span", "HomeKit Fusion");
    const body = make(root, "main", "", "shell");
    const intro = make(body, "div", "", "intro");
    make(intro, "h1", t("家居", "Home"));
    make(intro, "p", t("查看设备组合和 Apple 家庭的桥接状态。", "View your devices and the Apple Home bridge."), "muted");

    const bridge = make(body, "section", "", "surface bridge");
    const header = make(bridge, "div", "", "bridge-head bar");
    const label = make(header, "div", "", "bridge-label");
    icon(make(label, "span", "", "symbol"), "home-automation");
    const title = make(label, "div");
    make(title, "h2", t("Apple 家庭桥接", "Apple Home bridge"));
    this.bridgeStatus = make(title, "p", "", "summary muted");
    this.bridgeStatus.setAttribute("role", "status");
    const refresh = make(header, "button", t("刷新", "Refresh"));
    refresh.onclick = () => {
      this.status();
      this.cards?.refresh();
    };

    const pairing = make(bridge, "div", "", "pairing");
    const pairBar = make(pairing, "div", "", "bar");
    this.pairMessage = make(pairBar, "p", "", "muted");
    this.pairMessage.setAttribute("role", "status");
    this.pairMessage.hidden = true;
    this.reveal = make(pairBar, "button", t("显示配对码", "Show pairing code"), "reveal");
    this.reveal.hidden = true;
    this.reveal.setAttribute("aria-controls", "fusion-pairing-code");
    this.reveal.setAttribute("aria-expanded", "false");
    this.reveal.onclick = () => {
      if (this.codeOpen) this.closeCode();
      else this.revealCode();
    };
    this.secret = make(pairing, "div", "", "secret");
    this.secret.id = "fusion-pairing-code";
    this.secret.hidden = true;

    this.cards = make(body, "fusion-devices");
    this.cards.hass = this.ha;
    const diagnostics = make(body, "details", "", "surface diagnostics");
    make(diagnostics, "summary", t("发布详情与映射备份", "Published accessories and mapping backup"));
    this.details = make(diagnostics, "div");
    this.status();
  }

  async status() {
    const token = ++this.statusRequest;
    this.closeCode();
    this.info = null;
    this.reveal.hidden = true;
    this.pairMessage.hidden = true;
    this.details.replaceChildren();
    const t = translator(this.ha);
    this.bridgeStatus.textContent = t("正在读取桥接状态…", "Loading bridge status…");
    try {
      const info = await this.ha.callApi("GET", "homekit_fusion/status");
      if (token !== this.statusRequest || !this.isConnected) return;
      this.info = info;
      this.renderStatus();
    } catch {
      if (token !== this.statusRequest || !this.isConnected) return;
      this.bridgeStatus.textContent = t("桥接状态暂时不可用", "Bridge status unavailable");
      make(this.details, "p", t("请刷新后重试。", "Refresh to try again."), "muted");
    }
  }

  renderStatus() {
    const { info } = this;
    const t = translator(this.ha);
    const paired = info.paired ? t("已配对", "Paired") : t("未配对", "Not paired");
    const count = info.devices.length;
    this.bridgeStatus.textContent = info.blocked
      ? t("桥接已暂停", "Bridge paused")
      : paired + " · " + t(`${count} 件桥接配件`, `${count} bridged ${count === 1 ? "accessory" : "accessories"}`);
    this.reveal.hidden = info.paired || info.blocked;
    this.pairMessage.hidden = info.paired && !info.blocked;
    this.pairMessage.textContent = info.blocked
      ? t("请在集成选项里核对来源映射、重复发布与存储状态。", "Check mappings, duplicate exposure and storage in the integration.")
      : t("在私密环境下显示。配对码最多显示 60 秒。", "Reveal only in private. The code is visible for up to 60 seconds.");
    this.details.replaceChildren();
    const actions = make(this.details, "div", "", "bar");
    make(actions, "p", t("备份包含设备名称，请妥善保管。", "Keep this backup private. It contains device names."), "muted");
    make(actions, "button", t("导出映射", "Export mappings")).onclick = () => {
      const data = new Blob([JSON.stringify(info.backup, null, 2)], { type: "application/json" });
      const link = document.createElement("a");
      link.href = URL.createObjectURL(data);
      link.download = "fusion-mapping.json";
      link.click();
      setTimeout(() => URL.revokeObjectURL(link.href), 1000);
    };
    const list = make(this.details, "ul", "", "publish-grid");
    for (const device of info.devices) {
      const item = make(list, "li", "", "accessory");
      make(item, "h3", device.name);
      for (const source of device.sources) {
        const row = make(item, "div", "", "source");
        make(row, "p", source.slot + " · " + (source.entity || "—"));
        make(row, "p", !source.bridged ? t("仅 HA", "HA only")
          : source.available ? t("已确认状态", "State confirmed") : t("状态未确认", "State unconfirmed"), "muted");
      }
    }
  }

  closeCode(message = "") {
    const wasOpen = this.codeOpen;
    ++this.codeRequest;
    clearTimeout(this.timer);
    clearTimeout(this.expiry);
    this.codeOpen = false;
    if (!this.secret) return;
    const t = translator(this.ha);
    this.secret.replaceChildren();
    this.secret.hidden = true;
    this.reveal.textContent = t("显示配对码", "Show pairing code");
    this.reveal.setAttribute("aria-expanded", "false");
    if (message || wasOpen) {
      this.pairMessage.textContent = message ||
        t("在私密环境下显示。配对码最多显示 60 秒。", "Reveal only in private. The code is visible for up to 60 seconds.");
    }
  }

  revealCode() {
    if (!this.isConnected || !this.ha?.user?.is_admin || document.hidden ||
        !this.info || this.info.paired || this.info.blocked) return;
    const token = ++this.codeRequest;
    const t = translator(this.ha);
    this.codeOpen = true;
    this.reveal.textContent = t("隐藏配对码", "Hide pairing code");
    this.pairMessage.textContent = t("正在获取配对码…", "Fetching pairing code…");
    this.expiry = setTimeout(() => this.closeCode(), 60000);
    this.poll(token, true);
  }

  async poll(token, reveal) {
    const t = translator(this.ha);
    try {
      const info = await this.ha.callApi("POST", "homekit_fusion/pairing", { reveal });
      if (token !== this.codeRequest || !this.isConnected || document.hidden) return;
      if (info.paired) {
        this.closeCode();
        this.info = { ...this.info, paired: true };
        this.renderStatus();
        return;
      }
      if (reveal) {
        this.secret.hidden = false;
        this.reveal.setAttribute("aria-expanded", "true");
        const image = make(this.secret, "img");
        image.alt = t("Apple 家庭配对二维码", "Apple Home pairing QR code");
        image.src = "data:image/svg+xml;base64," + info.qr;
        make(this.secret, "code", info.pin);
        this.pairMessage.textContent = t("用 Apple 家庭扫码，或手动输入配对码。", "Scan in Apple Home or enter the code manually.");
      }
      this.timer = setTimeout(() => this.poll(token, false), 1500);
    } catch {
      if (token === this.codeRequest) {
        this.closeCode(t("暂时无法配对。可刷新桥接状态后重试。", "Pairing is unavailable. Refresh the bridge status to try again."));
      }
    }
  }
}

if (!customElements.get("homekit-fusion")) {
  customElements.define("homekit-fusion", FusionPairing);
}
