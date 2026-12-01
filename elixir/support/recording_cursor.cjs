// Playwright captures page pixels. Paint the pointer at the coordinates of
// the real browser events without affecting click targets.
function drawRecordingCursor() {
  if (!document.body) {
    addEventListener("DOMContentLoaded", drawRecordingCursor, { once: true });
    return;
  }
  const cursor = document.createElementNS("http://www.w3.org/2000/svg", "svg");
  cursor.setAttribute("aria-hidden", "true");
  cursor.setAttribute("viewBox", "0 0 24 30");
  cursor.style.cssText = "position:fixed;left:0;top:0;width:23px;height:29px;pointer-events:none;z-index:2147483647;visibility:hidden";
  cursor.innerHTML = '<path d="M2 2L2 24L8 18L13 28L18 25L13 16L22 16Z" fill="white" stroke="#111827" stroke-width="1.5" stroke-linejoin="round"/>';
  document.body.append(cursor);
  window.addEventListener("pointermove", ({ clientX, clientY }) => {
    cursor.style.visibility = "visible";
    cursor.style.transform = `translate(${clientX - 2}px, ${clientY - 2}px)`;
  }, true);
}

async function pointAt(page, target) {
  await target.scrollIntoViewIfNeeded();
  const bounds = await target.boundingBox();
  if (!bounds) throw new Error("The demo target must be visible.");
  await page.mouse.move(bounds.x + bounds.width / 2, bounds.y + bounds.height / 2, { steps: 18 });
}

module.exports = { drawRecordingCursor, pointAt };
