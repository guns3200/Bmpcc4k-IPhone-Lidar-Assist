import cv2, numpy as np, sys
cap = cv2.VideoCapture(sys.argv[1]); fps = cap.get(cv2.CAP_PROP_FPS)
rows = []; i = 0
while True:
    ok, f = cap.read()
    if not ok: break
    if i % 6 == 0:                                   # 4 samples per second at 24 fps
        g = cv2.cvtColor(f, cv2.COLOR_BGR2GRAY)
        h, w = g.shape
        hsv = cv2.cvtColor(f, cv2.COLOR_BGR2HSV)
        rowmean = g.mean(axis=1)
        live = np.where(rowmean > 25)[0]                 # skip the letterbox bars
        top, bot = (live[0] + 4, live[-1] - 4) if len(live) else (0, h)
        dark = (hsv[..., 2] < 55).astype(np.uint8)   # black T-shirt
        dark[:top, :] = 0; dark[bot:, :] = 0
        dark[:, int(w * 0.62):] = 0                  # ignore the fridge / shelf on the right
        dark = cv2.morphologyEx(dark, cv2.MORPH_OPEN, np.ones((9, 9), np.uint8))
        n, lab, st, _ = cv2.connectedComponentsWithStats(dark)
        subj = bg = np.nan; shirtw = np.nan
        if n > 1:
            k = 1 + np.argmax(st[1:, cv2.CC_STAT_AREA])
            x, y, bw, bh, area = st[k]
            if area > 4000:
                shirtw = bw
                hy0, hy1 = max(0, y - int(0.75 * bw)), max(1, y - int(0.05 * bw))   # head and neck above the shirt
                hx0, hx1 = x + int(0.15 * bw), x + int(0.85 * bw)
                roi = g[hy0:hy1, hx0:hx1]
                if roi.size > 400:
                    lap = cv2.Laplacian(roi, cv2.CV_64F)
                    subj = lap.var() / (roi.std() ** 2 + 1)                              # contrast-normalised
        # background reference: door hinge-side frame on the left wall, fixed spot
        broi = g[int(h * .25):int(h * .75), int(w * .08):int(w * .14)]
        bl = cv2.Laplacian(broi, cv2.CV_64F); bg = bl.var() / (broi.std() ** 2 + 1)
        rows.append((i / fps, subj, bg, shirtw))
    i += 1
for t, s, b, sw in rows:
    print(f"{t:5.2f}  subject {s:7.3f}  background {b:7.3f}  shirt_px {sw}")
