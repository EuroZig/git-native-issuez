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
		if (!sheet || !sheet.hasAttribute("data-open")) return;
		if (e.key === "Escape") setNav(false);
		// Keep Tab inside the open menu.
		if (e.key === "Tab") {
			var f = sheet.querySelectorAll("a[href], button:not([disabled])");
			if (!f.length) return;
			var first = f[0], last = f[f.length - 1];
			if (e.shiftKey && document.activeElement === first) { last.focus(); e.preventDefault(); }
			else if (!e.shiftKey && document.activeElement === last) { first.focus(); e.preventDefault(); }
			else if (!sheet.contains(document.activeElement)) { first.focus(); e.preventDefault(); }
		}
	});
	// The menu is a sheet below 900px only: growing past it closes the sheet.
	var navQuery = matchMedia("(max-width: 899px)");
	navQuery.addEventListener("change", function (q) {
		if (!q.matches && sheet && sheet.hasAttribute("data-open")) {
			sheet.removeAttribute("data-open");
			if (openBtn) openBtn.setAttribute("aria-expanded", "false");
			document.body.style.overflow = "";
		}
	});

	// The docs sidebar is a collapsible <details> on phones, always open on
	// wider screens, which hide its toggle.
	var docsNav = document.querySelector(".docs-nav");
	if (docsNav) {
		var phone = matchMedia("(max-width: 767px)");
		var fitNav = function () { docsNav.open = !phone.matches; };
		fitNav();
		phone.addEventListener("change", fitNav);
	}

	function copy(text, btn) {
		navigator.clipboard.writeText(text).then(function () {
			var icon = btn.querySelector(".icon");
			icon.classList.replace("i-copy", "i-check");
			btn.setAttribute("aria-label", "Copied");
			setTimeout(function () {
				icon.classList.replace("i-check", "i-copy");
				btn.setAttribute("aria-label", "Copy");
			}, 1500);
		}).catch(function () {});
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
	// while hovered or focused, once paused or a slide is picked, or with
	// reduced motion.
	document.querySelectorAll("[data-carousel]").forEach(function (carousel) {
		var track = carousel.querySelector("[data-carousel-track]");
		if (!track) return;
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

		// Auto-advance runs until the reader stops it with the pause button or
		// picks a slide themselves (a tab, a step, a dot, a swipe).
		var auto = !matchMedia("(prefers-reduced-motion: reduce)").matches;
		var pauseBtn = carousel.querySelector("[data-carousel-pause]");
		function setAuto(on) {
			auto = on;
			if (!pauseBtn) return;
			pauseBtn.setAttribute("aria-label", on ? "Pause the slideshow" : "Play the slideshow");
			pauseBtn.setAttribute("aria-pressed", on ? "false" : "true");
			var icon = pauseBtn.querySelector(".icon");
			if (icon) icon.className = "icon " + (on ? "i-pause" : "i-play");
		}
		setAuto(auto);
		if (pauseBtn) pauseBtn.addEventListener("click", function () { setAuto(!auto); });

		controls.forEach(function (c) {
			c.addEventListener("click", function () { setAuto(false); show(Number(c.dataset.slide) - 1); });
		});
		carousel.querySelectorAll("[data-carousel-step]").forEach(function (b) {
			b.addEventListener("click", function () { setAuto(false); show(current + Number(b.dataset.carouselStep)); });
		});
		["touchstart"].forEach(function (e) {
			track.addEventListener(e, function () { setAuto(false); }, { passive: true });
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
		setInterval(function () {
			if (auto && !paused && !document.hidden) show(current + 1);
		}, 6000);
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
