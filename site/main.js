const copy = document.querySelector("button");
if (navigator.clipboard) {
  copy.hidden = false;
  copy.setAttribute("aria-live", "polite");
  copy.onclick = async () => {
    try {
      await navigator.clipboard.writeText(
        document.querySelector("code").textContent,
      );
      copy.textContent = "Copied";
    } catch {
      copy.textContent = "Select text to copy";
    }
  };
}
if (window.gsap && window.ScrollTrigger && window.Lenis) {
  gsap.registerPlugin(ScrollTrigger);
  const motion = gsap.matchMedia();
  motion.add("(prefers-reduced-motion: no-preference)", () => {
    const scroll = new Lenis({ anchors: true, autoRaf: true });
    scroll.on("scroll", ScrollTrigger.update);
    gsap.from(".hero h1, .hero p, .hero .actions, .art", {
      y: 22,
      duration: 0.7,
      stagger: 0.08,
      ease: "power3.out",
    });
    const headings = [...document.querySelectorAll("h2")];
    for (const heading of headings) {
      const label = heading.textContent;
      heading.setAttribute("aria-label", label);
      heading.replaceChildren(
        ...label.split(" ").map((word) => {
          const span = document.createElement("span");
          span.textContent = word + " ";
          span.style.display = "inline-block";
          span.style.whiteSpace = "pre";
          span.setAttribute("aria-hidden", "true");
          return span;
        }),
      );
      gsap.from(heading.children, {
        y: 16,
        stagger: 0.065,
        duration: 0.45,
        scrollTrigger: { trigger: heading, start: "top 92%" },
      });
    }
    const refresh = () => ScrollTrigger.refresh();
    const observer = new ResizeObserver(refresh);
    observer.observe(document.querySelector("main"));
    document.fonts.ready.then(refresh);
    return () => {
      observer.disconnect();
      scroll.destroy();
      for (const h of headings) h.textContent = h.getAttribute("aria-label");
    };
  });
  window.addEventListener("pagehide", (e) => {
    if (!e.persisted) motion.revert();
  });
}
