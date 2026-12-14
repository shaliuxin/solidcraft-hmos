import native from 'libsolidcraft.so';
import { common } from '@kit.AbilityKit';
import { fileIo, fileUri, picker } from '@kit.CoreFileKit';
import { i18n } from '@kit.LocalizationKit';
import { BusinessError, deviceInfo } from '@kit.BasicServicesKit';
import { display } from '@kit.ArkUI';
import { inputMethod } from '@kit.IMEKit';
import { SYSTEM_THEME_DARK, SYSTEM_THEME_LIGHT } from '../SystemTheme';

// Mirrors the Rust `Config` deserialized in native/rust/src/lib.rs.
class NativeConfig {
  files: string;
  documents: string;
  scale: number;
  language: string;
  systemLocale: string;
  displayP3: boolean;
  systemTheme: string;
  fullscreen: boolean;
  deviceType: string;
  widthVp: number;
  constructor(files: string, documents: string, scale: number, language: string, systemLocale: string,
              displayP3: boolean, systemTheme: string, fullscreen: boolean, deviceType: string, widthVp: number) {
    this.files = files;
    this.documents = documents;
    this.scale = scale;
    this.language = language;
    this.systemLocale = systemLocale;
    this.displayP3 = displayP3;
    this.systemTheme = systemTheme;
    this.fullscreen = fullscreen;
    this.deviceType = deviceType;
    this.widthVp = widthVp;
  }
}

/**
 * 系统语言的完整 BCP-47 标签（如 `zh-Hans-CN`）：Rust 侧用它决定界面语言，也据此挑中文字体。
 * getSystemLocale 在个别设备上可能不可用，退回只带语言的 getSystemLanguage。
 */
function systemLocaleTag(): string {
  try {
    const locale = i18n.System.getSystemLocale();
    if (locale && locale.length > 0) {
      return locale;
    }
  } catch (error) {
    console.info(`System locale unavailable: ${(error as Error).message}`);
  }
  return i18n.System.getSystemLanguage();
}

class NativeMessage { kind: string = ''; text: string = ''; }

@Entry
@Component
struct Index {
  @State private failure: string = '';
  @State private initialized: boolean = false;
  @State private startupVisible: boolean = true;
  @State private startupOpacity: number = 1;
  private alive: boolean = false;
  private generation: number = 0;
  private context: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
  @State private deviceScale: number = 1;
  // 中文输入法（官方「自定义编辑框」方案，与 DeckCraft/WordCraft/GridCraft 同一修法）：
  // attach 前必须先有一个获焦的 ArkUI 编辑组件（XComponent 原生表面不算），
  // 且监听器必须在 attach 成功之后注册（提前注册抛 12800009，键盘完全不弹）。
  private imeController: inputMethod.InputMethodController | undefined = undefined;
  private imeAttached: boolean = false;
  private imeShown: boolean = false;
  // 软键盘面板真实显隐（sendKeyboardStatus SHOW/HIDE）。硬件字符键转发判据用它而非
  // imeShown：attach 成功即置 imeShown=true 与面板是否真弹出无关（桌面形态常态不弹）。
  private imePanelShown: boolean = false;
  private imeInComposition: boolean = false;
  private imeBound: boolean = false;
  private imeWanted: boolean = false;
  // 系统侧软键盘被抢自愈计数：系统对话框等抢焦点时 inputmethod_service 会 RemoveClientInfo
  // 移除本应用 client，此后软键盘提交全部落空；egui 焦点不变 => Rust 不再发 'ime show'
  // => 永不重 attach。判据：应用主动收起会先置 imeWanted=false，故 HIDE 且 imeWanted=true
  // 必为系统侧被抢 => scheduleImeHeal 重走 attach 链；连续 4 次封顶防焦点震荡循环。
  private imeHealTries: number = 0;
  private imeHealPending: boolean = false;
  // 硬件键盘修饰键状态：IME 锚点持焦期间 onKeyEvent 会截获硬件事件；修饰键自身
  // 不产生文本，需要自行跟踪。键码取自 SDK 官方头文件
  // multimodalinput/oh_key_code.h：CTRL=2072/2073、SHIFT=2047/2048、ALT=2045/2046。
  private keyCtrl: boolean = false;
  private keyShift: boolean = false;
  private keyAlt: boolean = false;
  // 热启动（应用已在前台）时，系统"用其它应用打开"走 Ability.onNewWant，它把 URI 写进
  // AppStorage；这里用 @Watch 监听，一旦写入就立即在已加载的页面里消费。冷启动由
  // initializeHost 在页面首帧读取 AppStorage，两者互补，覆盖冷/热两种打开方式。
  @StorageLink('solidcraftOpenWant') @Watch('onOpenWantArrived') private pendingOpenUri: string = '';

  aboutToAppear(): void {
    console.info('SolidCraft native page appearing');
    this.alive = true;
    this.generation++;
    this.initializeHost(this.generation);
    // 启动兜底：遮罩盖在 XComponent 之上，若首帧通知因任何原因没到，它会永久遮住原生画面
    // （表现为满屏漆黑）。到点必须揭开。
    setTimeout((): void => { this.hideStartup(); }, 4000);
  }

  aboutToDisappear(): void {
    this.alive = false;
    this.generation++;
    this.initialized = false;
    native.active(false);
  }

  private async initializeHost(generation: number): Promise<void> {
    try {
      let scale: number = this.getUIContext().vp2px(1);
      this.deviceScale = scale;
      let systemTheme = AppStorage.get<string>('solidcraftSystemTheme') ?? '';
      if (systemTheme !== SYSTEM_THEME_DARK && systemTheme !== SYSTEM_THEME_LIGHT) {
        systemTheme = '';
      }
      const filesDir = this.context.filesDir;
      const documents = filesDir + '/Documents';
      try { fileIo.mkdirSync(documents, true); } catch (e) { /* exists */ }
      native.init(JSON.stringify(new NativeConfig(
          filesDir, documents, scale, i18n.System.getSystemLanguage(), systemLocaleTag(), false, systemTheme,
          false, deviceInfo.deviceType, this.getUIContext().px2vp(display.getDefaultDisplaySync().width))),
        (id: number, message: string, data: ArrayBuffer): void => { this.receive(id, message, data); });
      this.initialized = true;
      this.failure = '';
      // A file launched from the system shares its URI through onNewWant.
      const want = AppStorage.get<string>('solidcraftOpenWant');
      if (want && want.length > 0) {
        AppStorage.setOrCreate('solidcraftOpenWant', '');
        this.openWant(want);
      }
    } catch (error) {
      if (this.alive && generation === this.generation) { this.failure = (error as Error).message; }
    }
  }

  private onOpenWantArrived(): void {
    const uri = this.pendingOpenUri;
    if (uri && uri.length > 0 && this.alive) {
      AppStorage.setOrCreate('solidcraftOpenWant', '');
      this.openWant(uri);
    }
  }

  private openWant(uri: string): void {
    try {
      const path = new fileUri.FileUri(uri).path;
      const name = path.length > 0 ? path.substring(path.lastIndexOf('/') + 1) : 'document';
      const file = fileIo.openSync(path, fileIo.OpenMode.READ_ONLY);
      const bytes = this.readAll(file.fd);
      fileIo.closeSync(file);
      native.open(name, bytes);
    } catch (error) {
      console.error(`SolidCraft open want failed: ${(error as Error).message}`);
    }
  }

  private readAll(fd: number): ArrayBuffer {
    const chunks: ArrayBuffer[] = [];
    let total = 0;
    const bufSize = 1024 * 1024;
    while (true) {
      const buf = new ArrayBuffer(bufSize);
      const n = fileIo.readSync(fd, buf);
      if (n <= 0) { break; }
      chunks.push(n === bufSize ? buf : buf.slice(0, n));
      total += n;
    }
    const out = new Uint8Array(total);
    let offset = 0;
    for (const c of chunks) {
      out.set(new Uint8Array(c), offset);
      offset += c.byteLength;
    }
    return out.buffer;
  }

  private receive(id: number, message: string, data: ArrayBuffer): void {
    const request = JSON.parse(message) as NativeMessage;
    console.info(`SolidCraft native ${request.kind}: ${request.text}`);
    if (!this.alive) {
      if (id > 0) { native.reply(id, false, 'cancelled', new ArrayBuffer(0)); }
      return;
    }
    if (request.kind === 'error') {
      this.failure = request.text;
    } else if (request.kind === 'ready' || request.kind === 'first_frame') {
      this.failure = '';
      if (request.kind === 'first_frame') { this.revealEditor(); }
    } else if (request.kind === 'close') {
      this.context.terminateSelf();
    } else if (request.kind === 'url') {
      this.context.startAbility({ action: 'ohos.want.action.viewData', uri: request.text })
        .catch((error: BusinessError) => { console.error(`External link: ${error.message}`); });
    } else if (request.kind === 'open' || request.kind === 'file') {
      this.pickDocument(id, false);
    } else if (request.kind === 'save') {
      this.pickSave(id, request.text);
    } else if (request.kind === 'ime') {
      // Rust 通知：egui 文本字段获得/失去焦点 → 弹起/收起软键盘。
      this.setImeKeyboard(request.text === 'show');
    }
  }

  // ===================== 中文输入法（IME） =====================
  // 鸿蒙软键盘中文输入法走 InputMethod 框架，不经 XComponent 原始按键事件。
  // 顺序（真机实测，不可颠倒）：锚点获焦 → attach(true) → **attach 成功后**注册监听。

  private imeControllerOrGet(): inputMethod.InputMethodController | undefined {
    if (this.imeController) {
      return this.imeController;
    }
    try {
      const controller: inputMethod.InputMethodController = inputMethod.getController();
      this.imeController = controller;
      return controller;
    } catch (error) {
      console.error(`SolidCraft IME controller failed: ${(error as Error).message}`);
      return undefined;
    }
  }

  private bindImeListeners(controller: inputMethod.InputMethodController): void {
    if (this.imeBound) {
      return;
    }
    try {
      // insertText = 已确认上屏文本；setPreviewText = 拼音组合态；finishTextPreview = 组合结束；
      // deleteLeft = 退格（组合态内由键盘自行处理）；sendFunctionKey = 回车；sendKeyboardStatus = 显隐。
      controller.on('insertText', (text: string): void => {
        // 上屏即必然结束组合：在此复位标志。防止英文/直上屏路径未触发 finishTextPreview 时
        // imeInComposition 卡在 true，导致后续 deleteLeft 被永久抑制（搜索框退格失效根因）。
        this.imeInComposition = false;
        this.imeHealTries = 0;
        console.info(`SolidCraft IME insertText commit len=${text.length}`);
        this.sendIme('commit', text);
      });
      controller.on('setPreviewText', (text: string, _range: inputMethod.Range): void => {
        this.imeInComposition = (text.length > 0);
        console.info(`SolidCraft IME setPreviewText len=${text.length} composition=${this.imeInComposition}`);
        this.sendIme('preedit', text);
      });
      controller.on('finishTextPreview', (): void => {
        this.imeInComposition = false;
        console.info('SolidCraft IME finishTextPreview');
        this.sendIme('preedit', '');
      });
      controller.on('deleteLeft', (length: number): void => {
        console.info(`SolidCraft IME deleteLeft len=${length} composition=${this.imeInComposition}`);
        if (!this.imeInComposition) { this.sendIme('delete', String(length)); }
      });
      controller.on('sendFunctionKey', (_key: inputMethod.FunctionKey): void => { this.sendIme('enter', ''); });
      controller.on('sendKeyboardStatus', (status: inputMethod.KeyboardStatus): void => {
        this.imeShown = (status === inputMethod.KeyboardStatus.SHOW);
        this.imePanelShown = (status === inputMethod.KeyboardStatus.SHOW);
        // 系统侧被抢自愈：HIDE 且应用仍想要键盘 => 系统把 client 移除/键盘强收 => 重 attach。
        if (!this.imeShown && this.imeWanted) {
          this.scheduleImeHeal();
        }
      });
      this.imeBound = true;
      console.info('SolidCraft IME listeners bound');
    } catch (error) {
      console.warn(`SolidCraft IME bind failed: ${(error as Error).message}`);
    }
  }

  private async setImeKeyboard(show: boolean): Promise<void> {
    if (!this.alive) {
      return;
    }
    this.imeWanted = show;
    const controller = this.imeControllerOrGet();
    if (!controller) {
      return;
    }
    if (show) {
      try {
        this.getUIContext().getFocusController().requestFocus('solidcraft-ime-anchor');
      } catch (error) {
        console.warn(`SolidCraft IME anchor focus failed: ${(error as Error).message}`);
      }
      try {
        await controller.attach(true, this.imeTextConfig());
        this.imeAttached = true;
        this.imeShown = true;
        console.info('SolidCraft IME attached');
      } catch (error) {
        console.warn(`SolidCraft IME attach failed: ${(error as Error).message}`);
        try {
          await controller.showTextInput(inputMethod.RequestKeyboardReason.OTHER);
          this.imeAttached = true;
          this.imeShown = true;
        } catch (e2) {
          console.warn(`SolidCraft IME show failed: ${(e2 as Error).message}`);
        }
      }
      if (this.imeAttached) {
        this.bindImeListeners(controller);
        try {
          // PC 模式/外接键盘下 attach(true) 可能只出现悬浮工具栏，TOUCH 理由尝试强制展开面板。
          await controller.showTextInput(inputMethod.RequestKeyboardReason.TOUCH);
        } catch (error) {
          console.warn(`SolidCraft IME touch-show failed: ${(error as Error).message}`);
        }
      }
    } else {
      this.imeInComposition = false;
      try {
        if (this.imeAttached) { await controller.hideTextInput(); }
      } catch (error) {
        console.warn(`SolidCraft IME hide failed: ${(error as Error).message}`);
      }
      try {
        if (this.imeAttached) { await controller.detach(); }
      } catch (error) {
        // 未绑定 / 重复 detach：忽略。
      }
      this.imeAttached = false;
      this.imeShown = false;
      this.imePanelShown = false;
    }
  }

  // 系统侧软键盘被抢后自愈：重走「锚点获焦 → attach → 弹面板」链。仅由
  // sendKeyboardStatus=HIDE 且 imeWanted=true 触发（应用主动收起不会命中该判据）；
  // 连续 4 次封顶防焦点震荡循环，用户真实上屏（insertText）时计数归零。
  private scheduleImeHeal(): void {
    if (this.imeHealTries >= 4 || this.imeHealPending || !this.alive) {
      return;
    }
    this.imeHealPending = true;
    this.imeHealTries++;
    setTimeout(() => {
      this.imeHealPending = false;
      console.warn(`SolidCraft IME heal: keyboard hidden by system while wanted, re-attach (try ${this.imeHealTries})`);
      this.setImeKeyboard(true);
    }, 250);
  }

  // OHOS keycode → 字符：字母 A-Z=2017-2042 连续、数字 0-9=2000-2009 连续、空格=2050。
  // 大小写由 this.keyShift 决定（shift 键事件先于字符键到达 onKeyEvent）。
  private hwKeyChar(keyCode: number): string {
    if (keyCode >= 2017 && keyCode <= 2042) {
      const c: string = String.fromCharCode(keyCode - 2017 + 97);
      return this.keyShift ? c.toUpperCase() : c;
    }
    if (keyCode >= 2000 && keyCode <= 2009) { return String.fromCharCode(keyCode); }
    if (keyCode === 2050) { return ' '; }
    return '';
  }

  private imeTextConfig(): inputMethod.TextConfig {
    return {
      inputAttribute: {
        textInputType: inputMethod.TextInputType.TEXT,
        enterKeyType: inputMethod.EnterKeyType.NEWLINE,
        consumeKeyEvents: true,
      },
    };
  }

  private sendIme(op: string, text: string): void {
    if (!this.alive) {
      return;
    }
    native.input(JSON.stringify({ kind: 'ime', op, text }));
  }

  private async pickDocument(id: number, _gallery: boolean): Promise<void> {
    const generation = this.generation;
    // 指定本地用户目录为默认打开位置，让系统选择器直接落到"浏览"视图，
    // 绕开首次进入"推荐"云盘视图时的"操作失败，请重新连接设备或检查网络"弹窗与空列表。
    // 该 URI 是鸿蒙文件管理器的用户根目录；个别设备/权限下不被接受时，退回不带默认路径再选一次。
    const options = new picker.DocumentSelectOptions();
    options.maxSelectNumber = 1;
    options.defaultFilePathUri = 'file://docs/storage/Users/currentUser';
    let uris: Array<string>;
    try {
      uris = await new picker.DocumentViewPicker(this.context).select(options);
    } catch (error) {
      console.warn(`SolidCraft pick open: default path failed (${(error as Error).message}); retrying without default`);
      try {
        uris = await new picker.DocumentViewPicker(this.context).select(new picker.DocumentSelectOptions());
      } catch (err2) {
        const e = err2 as Error;
        console.error(`SolidCraft pick open FAILED: ${e.message}\n${e.stack ?? ''}`);
        native.reply(id, false, String(e.message ?? err2), new ArrayBuffer(0));
        return;
      }
    }
    if (!this.alive || generation !== this.generation || uris.length === 0) {
      console.info(`SolidCraft pick open: cancelled (alive=${this.alive} gen ${generation}!=${this.generation} n=${uris?.length})`);
      native.reply(id, false, 'cancelled', new ArrayBuffer(0));
      return;
    }
    const uriStr = uris[0];
    const info = new fileUri.FileUri(uriStr);
    const baseName = info.name || uriStr.substring(uriStr.lastIndexOf('/') + 1) || 'document';
    console.info(`SolidCraft pick open: uri=${uriStr} path=${info.path} name=${baseName}`);

    // 把 picker 授权的文件复制进沙箱 .inbox，Rust 侧再用 std::fs 按路径读取。
    // 关键：fileIo.copyFileSync 原生支持 picker 返回的 file:// URI（含非 ASCII 名），
    // 直接完成 URI→沙箱复制；不要自己 open+writeSync 循环——writeSync 的 buffer 参数
    // 必须是 ArrayBuffer/string，传 Uint8Array 视图会触发 "Invalid arraybuffer or options"。
    // 唯一性放在目录名上（时间戳子目录），文件名保持原样：Rust 侧用 file_name
    // 做标签页标题，加时间戳前缀会让标签显示成 "1793969144166_车形-探长"。
    const inbox = this.context.filesDir + '/.inbox';
    const slot = inbox + '/' + Date.now();
    try {
      fileIo.mkdirSync(slot, true);
    } catch (e) {
      // 目录已存在（同一毫秒内重复打开），复用即可。
    }
    const dst = slot + '/' + baseName;
    try {
      fileIo.copyFileSync(uriStr, dst);
    } catch (uriErr) {
      // 极少数情况下按 URI 复制失败，退回用解码后的真实路径复制。
      console.warn(`SolidCraft pick open: copySync by URI failed (${(uriErr as Error).message}); trying decoded path`);
      fileIo.copyFileSync(info.path, dst);
    }
    const size = fileIo.statSync(dst).size;
    console.info(`SolidCraft pick open: copied ${size} bytes -> ${dst}`);
    // 把沙箱路径回传给 Rust（open/file 读此路径，save 写此路径）。
    native.reply(id, true, dst, new ArrayBuffer(0));
  }

  // v1 limitation: the chosen name is written into the app sandbox (filesDir). True OS-level
  // "save to user location" needs a write-back request loop and is deferred.
  private async pickSave(id: number, suggested: string): Promise<void> {
    const generation = this.generation;
    try {
      const name = suggested.length > 0 ? suggested : 'model.solidcraft';
      if (!this.alive || generation !== this.generation) {
        native.reply(id, false, 'cancelled', new ArrayBuffer(0));
        return;
      }
      const path = this.context.filesDir + '/' + name;
      console.info(`SolidCraft save (sandbox) -> ${path}`);
      native.reply(id, true, path, new ArrayBuffer(0));
    } catch (error) {
      native.reply(id, false, (error as Error).message, new ArrayBuffer(0));
    }
  }

  private hideStartup(): void {
    if (!this.alive || !this.startupVisible) { return; }
    this.startupOpacity = 0;
    this.startupVisible = false;
  }

  private revealEditor(): void {
    if (!this.startupVisible) { return; }
    // 遮罩必须无条件消失：动画在任何环节失败都不能把原生画面永久盖住。
    try {
      this.getUIContext().animateTo({ duration: 320, curve: Curve.EaseOut, onFinish: (): void => this.hideStartup() },
        (): void => { this.startupOpacity = 0; });
    } catch (error) {
      console.warn(`Reveal animation failed: ${(error as Error).message}`);
      this.hideStartup();
    }
    // 兜底：动画若被系统丢弃（回调线程/丢帧），首帧之后必须让原生画面露出来。
    setTimeout((): void => this.hideStartup(), 600);
  }

  build() {
    Stack() {
      if (this.initialized) {
        XComponent({ id: 'solidcraft-native', type: XComponentType.SURFACE, libraryname: 'solidcraft' })
          .width('100%').height('100%')
          .onLoad((): void => {
            try { this.getUIContext().getFocusController().requestFocus('solidcraft-editor'); } catch (e) {}
          })
          // 不设 focusOnTouch：打字期间点击画布若把焦点抢回 XComponent（非编辑代理），
          // 会断开输入法绑定导致键盘收起；触摸/指针事件不经 ArkUI 焦点，不受影响。
          .id('solidcraft-editor').focusable(true).defaultFocus(true)
      }
      // 隐藏的 IME 锚点：输入法框架只认「获得焦点的编辑组件」为可输入位置，
      // attach 前必须先聚焦它（官方自定义编辑框方案）。
      // 必须是 TextInput（可编辑组件）而非 Text：框架按「获焦节点是否编辑组件」
      // 决定 needKB——桌面形态下 Text 锚点被判 notNeedKB，软键盘面板永不自动弹出
      // （2026-12-14 用户实测「所有输入框无法输入」根因之一）。
      TextInput({ text: '' })
        .id('solidcraft-ime-anchor')
        .focusable(true)
        .type(InputType.Normal)
        .width(1).height(1)
        .opacity(0)
        .hitTestBehavior(HitTestMode.None)
        // 窗口夺回焦点时框架会把焦点拉回锚点（AceFocus WinFocusMove onBlur→onFocus）。
        // 系统侧被抢自愈的第二触发点：此刻若「应用想要键盘但键盘未显示」再自愈一次，
        // 覆盖抢焦点发生在后台、status HIDE 自愈未能弹出面板的情形。
        .onFocus((): void => {
          // 锚点每次获焦都重置自愈计数：封顶只应拦「连续无效自愈」，不应永久熄灭。
          this.imeHealTries = 0;
          if (this.alive && this.imeWanted && !this.imeShown) { this.scheduleImeHeal(); }
        })
        .onKeyEvent((event: KeyEvent): boolean => {
          // 锚点持焦期间（输入法绑定中），硬件键盘事件派发到此处。只拦截
          // Backspace(2055)/ForwardDel(2071) 并转发给 native（native 已映射为
          // egui Key::Backspace/Delete）；字符键等其余按键保持系统原路径
          // （return false），避免双输入或改变既有行为。
          if (!this.alive) { return false; }
          let down: boolean = event.type === KeyType.Down;
          if (event.keyCode === 2072 || event.keyCode === 2073) { this.keyCtrl = down; }
          else if (event.keyCode === 2047 || event.keyCode === 2048) { this.keyShift = down; }
          else if (event.keyCode === 2045 || event.keyCode === 2046) { this.keyAlt = down; }
          if (event.keyCode === 2055 || event.keyCode === 2071) {
            native.input(JSON.stringify({
              kind: 'key', code: event.keyCode, action: down ? 0 : 1,
              ctrl: this.keyCtrl, shift: this.keyShift, alt: this.keyAlt, text: ''
            }));
            return true;
          }
          // 硬件/远程键盘字符键（含 TwinDesk 转发的 PC 敲键）：软键盘面板未显示时
          // 这是字符到达应用的唯一路径，转发并消费（return true）——否则字符被
          // 默认行为写进本不可见锚点或静默丢弃（2026-12-14 用户实测根因之一）。
          // 面板已真实显示（imePanelShown=true）时字符走 IME 引擎 insertText/组合
          // 路径，此处不重复转发，避免双输入；面板未显示时本转发是唯一字符通路。
          if (down && !this.imePanelShown) {
            // keyText 对注入/外置按键为空（2026-12-14 真机实证），改用 keycode 连续
            // 区间主映射：A-Z=2017-2042、0-9=2000-2009、空格=2050；keyText 仅兜底。
            let ch: string = this.hwKeyChar(event.keyCode);
            if (ch.length === 0) {
              const kt: string = event.keyText;
              if (kt.length === 1 && kt.charCodeAt(0) >= 32) { ch = kt; }
            }
            if (ch.length > 0) {
              console.info(`SolidCraft IME hw key commit code=${event.keyCode} ch=${JSON.stringify(ch)}`);
              this.sendIme('commit', ch);
              return true;
            }
          }
          return false;
        })
        .onBlur((): void => {
          // 焦点离开锚点时复位修饰键，避免 Ctrl/Shift/Alt 状态粘住。
          this.keyCtrl = false; this.keyShift = false; this.keyAlt = false;
          if (this.imeAttached) {
            this.imeAttached = false;
            this.imeShown = false;
            this.imePanelShown = false;
            console.info('SolidCraft IME anchor blurred, binding reset');
          }
        })
      if (this.startupVisible) {
        Column() {
          Column({ space: 18 }) {
            Image($r('app.media.app_icon')).width(76).height(76).borderRadius(18)
            Text('SolidCraft').fontSize(30).fontWeight(FontWeight.Medium).fontColor('#F4F4F5')
            Row({ space: 10 }) {
              LoadingProgress().width(18).height(18).color('#A5BFFF')
              Text(this.initialized ? '正在启动编辑器…' : '正在准备文档目录…')
                .fontSize(14).fontColor('#B8BAC2')
            }
          }
        }
        .width('100%').height('100%').justifyContent(FlexAlign.Center)
        .backgroundColor('#10203F').opacity(this.startupOpacity)
        .hitTestBehavior(HitTestMode.Block)
      }
      if (this.failure.length > 0) {
        Column() {
          Text('SolidCraft 原生运行错误').fontSize(20).fontColor('#FFFFFF')
          Text(this.failure).fontSize(14).fontColor('#FFFFFF').margin({ top: 12 })
          if (!this.initialized) {
            Button('重试').onClick((): void => { this.failure = ''; this.initializeHost(this.generation); })
          } else {
            Button('关闭提示').onClick((): void => { this.failure = ''; })
          }
        }.padding(24).backgroundColor('#DD262626').borderRadius(8).width('80%')
      }
    }.width('100%').height('100%').backgroundColor('#262626')
  }
}
