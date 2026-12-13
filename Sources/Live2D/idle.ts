// Compiled only with the user's local Cubism SDK for Web 5-r.5.
import { CubismFramework, Option } from '@framework/live2dcubismframework';
import { CubismModelSettingJson } from '@framework/cubismmodelsettingjson';
import { CubismUserModel } from '@framework/model/cubismusermodel';
import { CubismMotion } from '@framework/motion/cubismmotion';
import { CubismEyeBlink } from '@framework/effect/cubismeyeblink';
import { CubismWebGLOffscreenManager } from '@framework/rendering/cubismoffscreenmanager';

declare global {
  interface Window {
    webkit: { messageHandlers: { avatar: { postMessage(status: string): void } } };
    setPetVisible(visible: boolean): void;
  }
}

const shaders = './shaders/';
const notify = (message: string) => window.webkit.messageHandlers.avatar.postMessage(message);

async function asset(path: string): Promise<ArrayBuffer> {
  // Never interpret a model-provided filename as an absolute URL or as executable content.
  const parts = path.replaceAll('\\', '/').split('/');
  if (!path || parts.includes('..') || !parts[0]) throw Error('模型资源必须位于所选模型目录中。');
  const url = './assets/' + parts.map(encodeURIComponent).join('/');
  const response = await fetch(url).catch(() => null);
  if (!response?.ok) throw Error(`无法读取模型资源：${path}`);
  return response.arrayBuffer();
}

class IdleAvatar extends CubismUserModel {
  private idle?: CubismMotion;
  private breath = CubismFramework.getIdManager().getId('ParamBreath');
  private seconds = 0;

  async prepare(gl: WebGL2RenderingContext, size: number) {
    const data = await (await fetch('./model.json')).arrayBuffer();
    const settings = new CubismModelSettingJson(data, data.byteLength);
    this.loadModel(await asset(settings.getModelFileName()), true);
    if (!this.getModel() || !settings.getTextureCount()) throw Error('模型或贴图无效，请检查模型导出版本。');
    if (this._model.getCanvasWidth() > this._model.getCanvasHeight()) this._modelMatrix.setWidth(2);
    this.createRenderer(size, size);
    const renderer = this.getRenderer();
    renderer.startUp(gl);
    renderer.loadShaders(shaders);
    renderer.setIsPremultipliedAlpha(true);
    for (let i = 0; i < settings.getTextureCount(); i++) {
      const pixels = await asset(settings.getTextureFileName(i));
      const image = new Image();
      image.src = URL.createObjectURL(new Blob([pixels], { type: 'image/png' }));
      try {
        await image.decode();
        const texture = gl.createTexture();
        if (!texture) throw Error('显存不足，无法加载模型贴图。');
        gl.bindTexture(gl.TEXTURE_2D, texture);
        gl.pixelStorei(gl.UNPACK_PREMULTIPLY_ALPHA_WEBGL, 1);
        gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, gl.RGBA, gl.UNSIGNED_BYTE, image);
        gl.generateMipmap(gl.TEXTURE_2D);
        renderer.bindTexture(i, texture);
      } finally {
        URL.revokeObjectURL(image.src);
      }
    }
    const blinkIds = Array.from({ length: settings.getEyeBlinkParameterCount() },
      (_, i) => settings.getEyeBlinkParameterId(i));
    if (blinkIds.length) this._eyeBlink = CubismEyeBlink.create(settings);
    if (settings.getMotionCount('Idle')) {
      const motion = await asset(settings.getMotionFileName('Idle', 0));
      this.idle = this.loadMotion(motion, motion.byteLength, 'Idle', undefined, undefined, settings, 'Idle', 0, true);
      this.idle?.setEffectIds(blinkIds, []);
    }
  }

  draw(gl: WebGL2RenderingContext, size: number, delta: number) {
    this.seconds += delta;
    this._model.loadParameters();
    if (this.idle && this._motionManager.isFinished()) this._motionManager.startMotionPriority(this.idle, false, 1);
    const moving = this._motionManager.updateMotion(this._model, delta);
    this._model.saveParameters();
    if (!moving) {
      this._eyeBlink?.updateParameters(this._model, delta);
      this._model.setParameterValueById(this.breath, 0.5 - 0.5 * Math.cos(this.seconds * 1.7));
    }
    this._model.update();
    const offscreen = CubismWebGLOffscreenManager.getInstance();
    offscreen.beginFrameProcess(gl);
    gl.bindFramebuffer(gl.FRAMEBUFFER, null);
    gl.viewport(0, 0, size, size);
    gl.clearColor(0, 0, 0, 0);
    gl.clear(gl.COLOR_BUFFER_BIT | gl.DEPTH_BUFFER_BIT);
    const renderer = this.getRenderer();
    renderer.setMvpMatrix(this._modelMatrix);
    renderer.setRenderState(null, [0, 0, size, size]);
    renderer.drawModel(shaders);
    offscreen.endFrameProcess(gl);
    offscreen.releaseStaleRenderTextures(gl);
  }
}

async function run() {
  const canvas = document.querySelector('canvas')!;
  const gl = canvas.getContext('webgl2', { alpha: true, premultipliedAlpha: true });
  if (!gl) throw Error('WebGL 2 不可用。');
  const size = () => Math.max(1, Math.round(Math.min(innerWidth, innerHeight) * devicePixelRatio));
  canvas.width = canvas.height = size();
  const options = new Option();
  options.logFunction = () => {};
  CubismFramework.startUp(options);
  CubismFramework.initialize();
  const avatar = new IdleAvatar();
  await avatar.prepare(gl, canvas.width);

  let request = 0, last = 0, attempts = 0, ready = false;
  function frame(now: number) {
    request = requestAnimationFrame(frame);
    if (now - last < 1000 / 30 - 1) return;
    const side = size();
    if (side !== canvas.width) {
      canvas.width = canvas.height = side;
      avatar.setRenderTargetSize(side, side);
    }
    avatar.draw(gl!, side, last ? Math.min(0.1, (now - last) / 1000) : 0);
    last = now;
    // Shader loading is asynchronous. Keep the native portrait until a visible frame arrives.
    if (!ready && attempts++ % 6 === 0) {
      const pixels = new Uint8Array(side * side * 4);
      gl!.readPixels(0, 0, side, side, gl!.RGBA, gl!.UNSIGNED_BYTE, pixels);
      for (let i = 3; i < pixels.length; i += 4) {
        if (pixels[i] > 8) { ready = true; notify('ready'); break; }
      }
      if (!ready && attempts > 300) throw Error('模型未呈现，请检查贴图和着色器。');
    }
  }
  window.setPetVisible = visible => {
    cancelAnimationFrame(request);
    last = 0;
    if (visible) request = requestAnimationFrame(frame);
  };
  window.setPetVisible(true);
}

addEventListener('error', event => notify(event.message || '模型渲染失败。'), { once: true });
addEventListener('unhandledrejection', () => notify('模型或着色器加载失败。'), { once: true });
run().catch(error => notify(error.message || '模型加载失败。'));
