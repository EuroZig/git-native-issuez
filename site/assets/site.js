// Theme toggle, mobile navigation, copy buttons, the hero carousel and
// full-screen previews. No dependencies.
(function () {
	var root = document.documentElement;

	function currentTheme() {
		if (root.dataset.theme) return root.dataset.theme;
		return matchMedia("(prefers-color-scheme: dark)").matches ? "dark" : "light";
	}

	document.querySelectorAll("[data-theme-toggle]").forEach(function (btn) {
		btn.addEventListener("click", function () {
			var next = currentTheme() === "dark" ? "light" : "dark";
			root.dataset.theme = next;
			try { localStorage.setItem("theme", next); } catch (e) {}
		});
	});

	var sheet = document.getElementById("nav-sheet");
	var openBtn = document.querySelector("[data-nav-open]");
	var closeBtn = document.querySelector("[data-nav-close]");

	function setNav(open) {
		if (!sheet) return;
		if (open) sheet.setAttribute("data-open", "");
		else sheet.removeAttribute("data-open");
		if (openBtn) openBtn.setAttribute("aria-expanded", String(open));
		document.body.style.overflow = open ? "hidden" : "";
		(open ? closeBtn : openBtn) && (open ? closeBtn : openBtn).focus();
	}

	if (openBtn) openBtn.addEventListener("click", function () { setNav(true); });
	if (closeBtn) closeBtn.addEventListener("click", function () { setNav(false); });
	document.addEventListener("keydown", function (e) {
		if (e.key === "Escape" && sheet && sheet.hasAttribute("data-open")) setNav(false);
	});

	// The docs sidebar is a collapsible <details> on phones only.
	var docsNav = document.querySelector(".docs-nav");
	if (docsNav && matchMedia("(max-width: 767px)").matches) docsNav.open = false;

	function copy(text, btn) {
		navigator.clipboard.writeText(text).then(function () {
			var icon = btn.querySelector(".icon");
			icon.classList.replace("i-copy", "i-check");
			btn.setAttribute("aria-label", "Copied");
			setTimeout(function () {
				icon.classList.replace("i-check", "i-copy");
				btn.setAttribute("aria-label", "Copy");
			}, 1500);
		});
	}

	document.querySelectorAll("[data-copy]").forEach(function (btn) {
		btn.addEventListener("click", function () { copy(btn.dataset.copy, btn); });
	});

	// Copy buttons on code blocks. Console blocks copy only the commands.
	document.querySelectorAll(".prose pre").forEach(function (pre) {
		var code = pre.querySelector("code");
		if (!code) return;
		var btn = document.createElement("button");
		btn.type = "button";
		btn.className = "btn btn-ghost btn-icon copy-btn";
		btn.setAttribute("aria-label", "Copy");
		btn.innerHTML = '<span class="icon i-copy"></span>';
		btn.addEventListener("click", function () {
			var cmds = code.querySelectorAll(".command");
			var text = cmds.length
				? Array.prototype.map.call(cmds, function (c) { return c.textContent; }).join("\n")
				: code.textContent;
			copy(text, btn);
		});
		pre.appendChild(btn);
	});

	// Hero carousel: tabs pick a slide, the tab follows the slide in view
	// (also when swiped), and it advances on its own every 6 s, except
	// while hovered or focused, or with reduced motion.
	document.querySelectorAll("[data-carousel]").forEach(function (carousel) {
		var track = carousel.querySelector("[data-carousel-track]");
		// The tabs and the dots: each names its slide, counting from 1.
		var controls = Array.prototype.slice.call(carousel.querySelectorAll("[data-slide]"));
		var count = track.children.length;
		if (count === 0) return;
		var current = 0;

		function mark(i) {
			current = i;
			controls.forEach(function (c) {
				c.setAttribute("aria-current", Number(c.dataset.slide) - 1 === i ? "true" : "false");
			});
		}

		function show(i) {
			i = (i + count) % count;
			track.scrollTo({ left: i * track.clientWidth });
			mark(i);
		}

		controls.forEach(function (c) {
			c.addEventListener("click", function () { show(Number(c.dataset.slide) - 1); });
		});
		carousel.querySelectorAll("[data-carousel-step]").forEach(function (b) {
			b.addEventListener("click", function () { show(current + Number(b.dataset.carouselStep)); });
		});

		var settle;
		track.addEventListener("scroll", function () {
			clearTimeout(settle);
			settle = setTimeout(function () {
				var i = Math.round(track.scrollLeft / track.clientWidth);
				if (i !== current) mark(i);
			}, 80);
		});

		var paused = false;
		["mouseenter", "focusin"].forEach(function (e) {
			carousel.addEventListener(e, function () { paused = true; });
		});
		["mouseleave", "focusout"].forEach(function (e) {
			carousel.addEventListener(e, function () { paused = false; });
		});

		mark(0);
		if (!matchMedia("(prefers-reduced-motion: reduce)").matches) {
			setInterval(function () {
				if (!paused && !document.hidden) show(current + 1);
			}, 6000);
		}
	});

	// Full-screen preview: a [data-zoom] button around an image opens it in a
	// modal dialog. Esc, a click anywhere or the close button closes it.
	var zooms = document.querySelectorAll("[data-zoom]");
	if (zooms.length && typeof HTMLDialogElement === "function") {
		var box = document.createElement("dialog");
		box.className = "lightbox";
		box.setAttribute("aria-label", "Full-screen preview");
		box.innerHTML = '<button class="btn btn-ghost btn-icon lightbox-close" type="button" aria-label="Close preview"><span class="icon i-x"></span></button><img alt="">';
		document.body.appendChild(box);
		var big = box.querySelector("img");
		box.addEventListener("click", function () { box.close(); });
		box.addEventListener("close", function () { root.classList.remove("lightbox-open"); });
		zooms.forEach(function (btn) {
			btn.addEventListener("click", function () {
				var img = btn.querySelector("img");
				if (!img) return;
				big.src = img.currentSrc || img.src;
				big.alt = img.alt;
				root.classList.add("lightbox-open");
				box.showModal();
			});
		});
	}
})();
