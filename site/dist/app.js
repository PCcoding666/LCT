"use strict";

const $ = selector => document.querySelector(selector);
const $$ = selector => Array.from(document.querySelectorAll(selector));
const audio = $("#audio");
const seek = $("#seek");
const player = $("#demo");
const settings = $("#settings");
const menu = $(".menu");
const nav = $("#navigation");
const lang = $("#language");
let en = false;
let display = "both";
let current = -1;
let noticeTimeout;
const choose = (zh, english) => en ? english : zh;
const cues = [
  [0, "The first light touches the peaks.", "第一缕晨光洒上山巅。"],
  [3.96, "The valley is still asleep.", "山谷还在沉睡。"],
  [7.7, "Down by the lake, a bird calls.", "湖畔传来一声鸟鸣。"],
  [11.2, "Another answers from the pines.", "松林深处，另一只鸟应声而鸣。"],
  [14.9, "For a moment, I stand very still.", "那一刻，我静静地站在原地。"],
  [19.13, "Then the whole forest wakes up.", "接着，整座森林都醒了。"]
];

function label(button, text) {
  button.title = text;
  button.setAttribute("aria-label", text);
}

function icon(button, name) {
  button.querySelector("use").setAttribute("href", "#" + name);
}

function status(text) {
  clearTimeout(noticeTimeout);
  $(".notice").textContent = text;
  if (text) noticeTimeout = setTimeout(() => status(""), 2600);
}

function setMenu(open) {
  menu.setAttribute("aria-expanded", String(open));
  nav.classList.toggle("open", open);
  icon(menu, open ? "cross" : "menu");
}

function setSettings(open) {
  $("#adjustments").setAttribute("aria-expanded", String(open));
  settings.hidden = !open;
}

menu.onclick = () => setMenu(!nav.classList.contains("open"));
nav.onclick = () => setMenu(false);
$("#adjustments").onclick = () => setSettings(settings.hidden);
document.addEventListener("click", event => {
  if (!event.target.closest(".menu, nav")) setMenu(false);
  if (!event.target.closest("#adjustments, #settings")) setSettings(false);
});
document.addEventListener("keydown", event => {
  if (event.key !== "Escape") return;
  if (!settings.hidden) {
    setSettings(false);
    $("#adjustments").focus();
  }
  if (nav.classList.contains("open")) {
    setMenu(false);
    menu.focus();
  }
});
$(".nav-bar").addEventListener("focusout", event => {
  if (event.relatedTarget && !event.currentTarget.contains(event.relatedTarget)) setMenu(false);
});
player.addEventListener("focusout", event => {
  // A label click briefly clears focus before it moves to the radio button.
  if (event.relatedTarget && !player.contains(event.relatedTarget)) setSettings(false);
});

function updateButtons() {
  const playing = !audio.paused && !audio.ended;
  const title = playing ? choose("暂停演示", "Pause demo") : choose("播放演示", "Play demo");
  player.classList.toggle("playing", playing);
  for (const button of $$("[data-play]")) {
    icon(button, playing ? "pause" : "play");
    if (button.querySelector("span")) button.querySelector("span").textContent = title;
    else label(button, title);
  }
  icon($("#mute"), audio.muted ? "muted" : "volume");
  label($("#mute"), audio.muted ? choose("取消静音", "Unmute") : choose("静音", "Mute"));
  $("#mute").setAttribute("aria-pressed", String(audio.muted));
}

function setDisplay() {
  $("#original").hidden = display === "translation";
  $("#translation").hidden = display === "original";
  $(".pair").textContent = {
    both: choose("英语 → 简体中文", "EN → 中文"),
    original: choose("仅原文", "English"),
    translation: choose("仅译文", "Chinese")
  }[display];
}

function clock(seconds) {
  return Math.floor(seconds / 60) + ":" + String(Math.floor(seconds % 60)).padStart(2, "0");
}

function sync() {
  const duration = Number.isFinite(audio.duration) ? audio.duration : 24;
  const elapsed = audio.ended ? duration : audio.currentTime;
  seek.max = duration;
  seek.value = elapsed;
  $("#timer").textContent = clock(elapsed) + " / " + clock(Math.round(duration));
  seek.setAttribute("aria-valuetext", $("#timer").textContent);
  $(".track").style.setProperty("--pos", Math.min(100, elapsed / duration * 100) + "%");
  const index = cues.reduce((last, cue, i) => elapsed >= cue[0] ? i : last, 0);
  if (index === current) return;
  current = index;
  $("#original").textContent = cues[index][1];
  $("#translation").textContent = cues[index][2];
}

async function togglePlay() {
  if (!audio.paused) {
    audio.pause();
    return;
  }
  if (audio.ended) audio.currentTime = 0;
  try {
    status("");
    const playing = audio.play();
    const bounds = player.getBoundingClientRect();
    if (bounds.bottom > innerHeight || bounds.top < 0) player.scrollIntoView({block: "center"});
    await playing;
  } catch (error) {
    if (error.name !== "AbortError")
      status(choose("暂时无法播放，请重新载入页面。", "Audio unavailable. Try reloading the page."));
  }
}

for (const button of $$("[data-play]")) button.onclick = togglePlay;
for (const type of ["timeupdate", "loadedmetadata", "seeking", "ended"]) audio.addEventListener(type, sync);
for (const type of ["play", "pause", "ended", "volumechange"]) audio.addEventListener(type, updateButtons);
$("#mute").onclick = () => { audio.muted = !audio.muted; };
seek.oninput = () => { audio.currentTime = Number(seek.value); sync(); };
$("#size").oninput = event => player.style.setProperty("--size", event.target.value / 100);
for (const mode of $$('[name="display"]')) {
  mode.onchange = () => { display = mode.value; setDisplay(); };
}
$("#copy").onclick = async () => {
  const text = $$(".captions div:not([hidden])").map(el => el.textContent).join("\n");
  try {
    await navigator.clipboard.writeText(text);
    icon($("#copy"), "check");
    setTimeout(() => icon($("#copy"), "copy-icon"), 1400);
    status(choose("已复制当前字幕", "Caption copied"));
  } catch {
    const range = document.createRange();
    range.selectNodeContents($(".captions"));
    const selection = window.getSelection();
    selection.removeAllRanges();
    selection.addRange(range);
    status(choose("已选中，请手动复制", "Selected. Copy to clipboard manually."));
  }
};

const steps = $$(".steps details");
for (const [i, step] of steps.entries()) {
  step.addEventListener("toggle", () => {
    if (!step.open) return;
    steps.forEach(other => { if (other !== step) other.open = false; });
    $$(".screen").forEach((screen, index) => { screen.hidden = index !== i; });
    $("#window-title").textContent = ["LCT for macOS", "LCT", "Settings"][i];
  });
}

const titleZh = document.title;
const strings = $$("[data-en]").map(node => [node, node.innerHTML]);
const labels = $$("[data-label]").map(node => [node, node.getAttribute("aria-label")]);
function setLocale(english) {
  en = english;
  document.documentElement.lang = choose("zh-CN", "en");
  document.title = choose(titleZh, "LCT for Mac · Live bilingual captions and offline translation");
  for (const [node, original] of strings) {
    if (en) node.textContent = node.dataset.en;
    else node.innerHTML = original;
  }
  for (const [node, original] of labels) label(node, choose(original, node.dataset.label));
  lang.querySelector("span").textContent = choose("EN", "中文");
  label(lang, choose("Switch to English", "切换到中文"));
  status("");
  setDisplay();
  updateButtons();
  sync();
}

lang.onclick = () => {
  setLocale(!en);
  const url = new URL(location.href);
  url.searchParams.set("lang", en ? "en" : "zh");
  if (location.protocol.startsWith("http")) history.replaceState(null, "", url);
};
setLocale(new URL(location.href).searchParams.get("lang") === "en");

