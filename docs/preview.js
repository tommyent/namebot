const gallery = document.querySelector(".preview-gallery");
const link = gallery.querySelector(".preview");
const screenshots = link.querySelectorAll("img");
const switcher = gallery.querySelector(".preview-switcher");
const buttons = switcher.querySelectorAll("button");
const motion = matchMedia("(prefers-reduced-motion: no-preference)");
let current = 0;
let selectedManually = false;
let timer;

function showScreenshot(index) {
  current = index;
  link.href = screenshots[index].src;
  screenshots.forEach((image, position) => {
    image.setAttribute("aria-hidden", String(position !== index));
    buttons[position].setAttribute("aria-pressed", String(position === index));
  });
}

function restartRotation() {
  clearInterval(timer);
  if (motion.matches && !selectedManually && !document.hidden && !gallery.contains(document.activeElement)) {
    timer = setInterval(() => showScreenshot(1 - current), 5000);
  }
}

buttons.forEach((button, index) => {
  button.addEventListener("click", () => {
    selectedManually = true;
    clearInterval(timer);
    showScreenshot(index);
  });
});
gallery.addEventListener("focusin", () => clearInterval(timer));
gallery.addEventListener("focusout", () => queueMicrotask(restartRotation));
document.addEventListener("visibilitychange", restartRotation);
motion.addEventListener("change", () => {
  if (!motion.matches && !selectedManually) showScreenshot(0);
  restartRotation();
});
switcher.hidden = false;
restartRotation();
