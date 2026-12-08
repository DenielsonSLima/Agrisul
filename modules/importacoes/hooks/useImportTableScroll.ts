import { useEffect, type RefObject } from 'react';

export function useImportTableScroll(
  gridRef: RefObject<HTMLDivElement | null>,
  scrollbarRef: RefObject<HTMLDivElement | null>,
) {
  useEffect(() => {
    const grid = gridRef.current;
    const scrollbar = scrollbarRef.current;
    const table = grid?.querySelector('table');
    const header = table?.tHead;
    if (!grid || !scrollbar || !table || !header) return;

    const syncScrollbar = () => {
      if (scrollbar.scrollLeft !== grid.scrollLeft) scrollbar.scrollLeft = grid.scrollLeft;
    };

    const syncGrid = () => {
      if (grid.scrollLeft !== scrollbar.scrollLeft) grid.scrollLeft = scrollbar.scrollLeft;
    };

    let frame = 0;
    const positionHeader = () => {
      frame = 0;
      const gridTop = grid.getBoundingClientRect().top + grid.clientTop;
      const scrollbarHeight = scrollbar.offsetHeight;
      const headerHeight = header.offsetHeight;
      // The horizontal scroll container is the header's sticky reference box.
      const pinnedTop = Math.min(0, gridTop + grid.clientHeight - scrollbarHeight - headerHeight);
      const headerOffset = Math.max(0, pinnedTop + scrollbarHeight - gridTop);

      scrollbar.style.top = `${pinnedTop}px`;
      grid.style.setProperty('--imports-header-offset', `${headerOffset}px`);
      grid.style.setProperty('--imports-cell-scroll-margin', `${scrollbarHeight + headerHeight}px`);
    };

    const scheduleHeader = () => {
      if (!frame) frame = requestAnimationFrame(positionHeader);
    };
    const measure = () => {
      scrollbar.toggleAttribute('data-scrollable', grid.scrollWidth > grid.clientWidth);
      scrollbar.style.setProperty('--imports-table-width', `${grid.scrollWidth}px`);
      syncScrollbar();
      scheduleHeader();
    };

    const observer = new ResizeObserver(measure);
    observer.observe(grid);
    observer.observe(table);
    observer.observe(header);
    grid.addEventListener('scroll', syncScrollbar, { passive: true });
    scrollbar.addEventListener('scroll', syncGrid, { passive: true });
    window.addEventListener('scroll', scheduleHeader, { capture: true, passive: true });
    window.addEventListener('resize', scheduleHeader);
    measure();

    return () => {
      observer.disconnect();
      cancelAnimationFrame(frame);
      grid.removeEventListener('scroll', syncScrollbar);
      scrollbar.removeEventListener('scroll', syncGrid);
      window.removeEventListener('scroll', scheduleHeader, true);
      window.removeEventListener('resize', scheduleHeader);
      grid.style.removeProperty('--imports-header-offset');
      grid.style.removeProperty('--imports-cell-scroll-margin');
      scrollbar.style.removeProperty('--imports-table-width');
      scrollbar.style.removeProperty('top');
      scrollbar.removeAttribute('data-scrollable');
    };
  }, [gridRef, scrollbarRef]);
}
