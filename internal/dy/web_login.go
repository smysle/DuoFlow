package dy

import "encoding/json"

// LoginURL shows the login prompt when a session is absent.
const LoginURL = "https://www.douyin.com/user/self"

const captchaFrameSelector = "iframe[src*='/verifycenter/captcha/']"
const captchaSelector = captchaFrameSelector + ", #vc_captcha_wrapper, .captcha_verify_container, .vc-captcha-verify-container, #secsdk-captcha-drag-wrapper"
const secondVerifySelector = "#uc-second-verify *, .second-verify-mask, [class*='second_verify_mask'], [class*='face_auth_mask'], .vc-second-valid-container, .vc-second-valid-mask"
const visibleJS = `
const vis = e => {
  if (!e) return false;
  const r = e.getBoundingClientRect();
  return r.width > 0 && r.height > 0 && getComputedStyle(e).visibility === "visible";
};`

// CaptchaStateJS counts a captcha the page holds even without a box, as
// one whose frame has not loaded yet. The second verification has no
// hidden state of its own, so only a shown one counts.
const CaptchaStateJS = visibleJS + `
const el = document.querySelector("` + captchaSelector + `");
if (el) return getComputedStyle(el).visibility === "hidden" ? "hidden" : "shown";
return [...document.querySelectorAll("` + secondVerifySelector + `")].some(vis) ? "shown" : "none";`

// LoginStateJS reads the login the page shows: its code, the text about it, and
// whether Douyin asks to verify more than the scan. A code that expired is
// renewed, as its 刷新 does. It reads DOM state without patching fetch or XHR
// natives so Douyin's security SDK (uc-secure-tool-detect) does not flag hooks.
// All syntax stays compatible with Android 9's stock Chrome 66-79 WebView.
const LoginStateJS = visibleJS + `
if (window.__mdSignPage) return { src: "", scanned: false, expired: false, verify: false, signedIn: false, captchaHidden: false };
const captchaHidden = [...document.querySelectorAll("` + captchaFrameSelector + `")].some(e => getComputedStyle(e).visibility === "hidden");
const hasCaptcha = captchaHidden || [...document.querySelectorAll("` + captchaSelector + `")].some(vis)
  || [...document.querySelectorAll("#captcha_container > *")].some(e => e.id !== "nocaptcha-container" && !e.classList.contains("nocaptcha-container") && vis(e));
const hasSecondVerify = [...document.querySelectorAll("` + secondVerifySelector + `")].some(vis);
const qrHidden = e => {
  if (!e || e.closest("#uc-second-verify, .vc-second-valid-container")) return true;
  const cs = getComputedStyle(e);
  return cs.display === "none" || cs.visibility === "hidden" || cs.opacity === "0";
};
const qrDims = e => {
  const r = e.getBoundingClientRect();
  let w = r.width, h = r.height;
  if (w === 0 || h === 0) {
    if (e.tagName === "IMG") { w = e.naturalWidth || 0; h = e.naturalHeight || 0; }
    else if (e.tagName === "CANVAS") { w = e.width || 0; h = e.height || 0; }
  }
  return { w, h, laidOut: r.width > 0 && r.height > 0 };
};
const qrSquare = (d, minSide) => d.w >= minSide && d.h >= minSide && d.w <= 460 && Math.abs(d.w - d.h) <= Math.max(12, d.w * 0.15);
const qrHint = e => {
  let cur = e;
  for (let i = 0; i < 6 && cur; i++) {
    const meta = ((cur.id || "") + " " + (typeof cur.className === "string" ? cur.className : "") + " " + (cur.getAttribute && (cur.getAttribute("alt") || cur.getAttribute("aria-label")) || "")).toLowerCase();
    if (/qr|qrcode|scan|login|passport|sso|auth/.test(meta)) return true;
    cur = cur.parentElement;
  }
  return false;
};
const body = document.body ? document.body.innerText : "";
const loginContext = /扫码|二维码|登录/.test(body) || !!document.querySelector("[id*='douyin_login'], [class*='login'], [class*='qrcode']");
const imgToDataURL = async e => {
  const s = e.currentSrc || e.src || "";
  if (!s) return "";
  if (s.startsWith("data:image/")) return s;
  try {
    const w = e.naturalWidth || Math.round(e.getBoundingClientRect().width) || 0;
    const h = e.naturalHeight || Math.round(e.getBoundingClientRect().height) || 0;
    if (w >= 80 && h >= 80) {
      const cv = document.createElement("canvas");
      cv.width = w; cv.height = h;
      cv.getContext("2d").drawImage(e, 0, 0, w, h);
      const out = cv.toDataURL("image/png");
      if (out && out.length > 200) return out;
    }
  } catch (err) {}
  try {
    const resp = await fetch(s, { credentials: "include" });
    if (!resp.ok) return "";
    const blob = await resp.blob();
    return await new Promise(resolve => {
      const fr = new FileReader();
      fr.onload = () => resolve(typeof fr.result === "string" && fr.result.startsWith("data:image/") ? fr.result : "");
      fr.onerror = () => resolve("");
      fr.readAsDataURL(blob);
    });
  } catch (err) {
    return "";
  }
};
let qrEl = null;
let qrSrc = "";
if (!hasCaptcha && !hasSecondVerify) {
  const imgs = [...document.querySelectorAll("img")];
  const dataImg = imgs.find(e => {
    if (qrHidden(e) || !e.src || !e.src.startsWith("data:image/")) return false;
    const d = qrDims(e);
    return (d.laidOut && d.w >= 100 && Math.abs(d.w - d.h) < 8) || qrSquare(d, 80);
  });
  if (dataImg) {
    qrEl = dataImg;
    qrSrc = dataImg.src;
  }
  if (!qrSrc) {
    const canvases = [...document.querySelectorAll("canvas")];
    for (let i = 0; i < canvases.length; i++) {
      const cv = canvases[i];
      if (qrHidden(cv)) continue;
      const d = qrDims(cv);
      if (!qrSquare(d, 80)) continue;
      if (!qrHint(cv) && !loginContext) continue;
      try {
        const out = cv.toDataURL("image/png");
        if (out && out.startsWith("data:image/") && out.length > 200) {
          qrEl = cv;
          qrSrc = out;
          break;
        }
      } catch (err) {}
    }
  }
  if (!qrSrc) {
    const urlImg = imgs.find(e => {
      if (qrHidden(e)) return false;
      const s = e.currentSrc || e.src || "";
      if (!s || s.startsWith("data:image/")) return false;
      if (!s.startsWith("blob:") && !s.startsWith("http://") && !s.startsWith("https://")) return false;
      const d = qrDims(e);
      if (!qrSquare(d, 80)) return false;
      return qrHint(e) || /qr|qrcode|passport|sso/i.test(s);
    });
    if (urlImg) {
      const converted = await imgToDataURL(urlImg);
      if (converted) {
        qrEl = urlImg;
        qrSrc = converted;
      }
    }
  }
}
let qrPanel = qrEl;
for (let i = 0; i < 4 && qrPanel && qrPanel.parentElement; i++) qrPanel = qrPanel.parentElement;
const near = qrPanel ? qrPanel.innerText || "" : "";
const scanAvatar = document.getElementById("douyin_login_comp_scan_code_avatar");
const scanDesc = document.getElementById("douyin_login_comp_scan_code_avatar_desc_id");
const scanText = vis(scanDesc) ? scanDesc.innerText : "";
const expiredEl = document.getElementById("douyin_login_comp_scan_code_qrcode_expired");
const hasExpiredControl = vis(expiredEl);
const expired = !hasCaptcha && !hasSecondVerify && (hasExpiredControl || /失效|过期/.test(near));
if (expired) {
  const scope = hasExpiredControl ? expiredEl : qrPanel;
  const r = scope ? ([...scope.querySelectorAll("*")].find(e => e.children.length === 0 && /刷新/.test(e.textContent || "") && vis(e)) || (hasExpiredControl ? expiredEl : null)) : null;
  if (r) r.click();
}
const profile = document.readyState === "complete" && /抖音号/.test(body) && !/未登录|扫码登录/.test(body);
const verifyText = /身份验证|安全验证|短信验证|二次验证|扫码验证|刷脸验证|验证身份|验证登录密码|接收短信验证码|请使用验证码登录|本次登录需|当前账号未激活/.test(body);
const verify = hasCaptcha || hasSecondVerify || (!qrEl && !profile && verifyText);
const scanned = !expired && !verify && (vis(scanAvatar) || /扫码成功|确认登录|手机上确认|上进行确认|正在登录/.test(near + "\n" + scanText));
const signedIn = !qrEl && !verify && !scanned && !expired && profile;
if (!qrEl && !expired && !verify && !scanned && !signedIn && !window.__mdNoTabClick && !window.__mdQRTabClicked) {
  const tab = [...document.querySelectorAll("button, div, span, li, a")].find(e => e.children.length === 0 && (e.textContent || "").trim() === "扫码登录" && vis(e));
  if (tab) { window.__mdQRTabClicked = true; tab.click(); }
}
return { src: qrSrc, scanned, expired, verify, signedIn, captchaHidden };`

// LoginCheckJS asks Douyin whether the WebView’s session can access its profile.
const LoginCheckJS = `try {
	const resp = await fetch("/aweme/v1/web/user/profile/self/?device_platform=webapp&aid=6383&channel=channel_pc_web", { credentials: "include" });
	const r = await resp.json();
	if (!r || typeof r.status_code !== "number") return "unknown";
	if (r.status_code === 0 && r.user && r.user.sec_uid) return "valid";
	if (r.status_code === 8 || (r.status_code === 0 && (!r.user || !r.user.sec_uid))) return "invalid";
	return "unknown";
} catch (e) {
	return "unknown";
}`

const ssoQRQuery = "service=https%3A%2F%2Fwww.douyin.com&need_logo=false&need_short_url=true&device_platform=web_app&aid=6383&account_sdk_source=sso&sdk_version=2.2.7-beta.6&language=zh"

// SSOGetQRCodeJS requests a login QR code directly from sso.douyin.com inside a
// WebView at https://sso.douyin.com/ (where ByteDance's lightweight ES5 WAF has
// already run), bypassing modern React bundles on older Android TV WebViews.
const SSOGetQRCodeJS = `try {
	const resp = await fetch("/get_qrcode/?` + ssoQRQuery + `", { credentials: "include" });
	const text = await resp.text();
	const r = JSON.parse(text);
	const d = (r && r.data) || {};
	return {
		ok: !!(r && r.error_code === 0 && d.token && (d.qrcode || d.qrcode_index_url)),
		token: String(d.token || ""),
		qrcode: String(d.qrcode || ""),
		qrcodeUrl: String(d.qrcode_index_url || ""),
		errorCode: Number(r && r.error_code || 0),
		description: String((r && r.description) || d.description || "")
	};
} catch (e) {
	return { ok: false, token: "", qrcode: "", qrcodeUrl: "", errorCode: -1, description: String(e && e.message || e) };
}`

// SSOCheckQRCodeJS polls sso.douyin.com/check_qrconnect/ for a previously
// requested QR token inside the same sso.douyin.com WebView origin.
func SSOCheckQRCodeJS(token string) string {
	return `try {
	const resp = await fetch("/check_qrconnect/?token=" + encodeURIComponent(` + strconvQuote(token) + `) + "&` + ssoQRQuery + `", { credentials: "include" });
	const text = await resp.text();
	const r = JSON.parse(text);
	const d = (r && r.data) || {};
	return {
		ok: !!(r && r.error_code === 0),
		status: String(d.status || ""),
		redirectUrl: String(d.redirect_url || ""),
		errorCode: Number(r && r.error_code || 0),
		description: String((r && r.description) || d.description || "")
	};
} catch (e) {
	return { ok: false, status: "", redirectUrl: "", errorCode: -1, description: String(e && e.message || e) };
}`
}

func strconvQuote(s string) string {
	b, _ := json.Marshal(s)
	return string(b)
}
