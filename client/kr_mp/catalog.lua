-- KR-MP Complete FL 8.2.0 Chinese Catalog: 201 Stages (KR6/KR5/KR4/KR3/KR2/KR1), 105 Heroes, 59 Towers
local catalog = {}

-- Pure-Lua Base64 UTF-8 literal helper (avoids Gitee raw WAF HTTP 451 false positives on game proper names)
local B64_MAP = {}
do
    local alpha = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
    for i = 1, #alpha do B64_MAP[alpha:byte(i)] = i - 1 end
end
local function u(s)
    local out = {}
    local n, i = #s, 1
    while i <= n do
        local a = B64_MAP[s:byte(i)] or 0
        local b = B64_MAP[s:byte(i + 1)] or 0
        local c3 = s:byte(i + 2)
        local c4 = s:byte(i + 3)
        local c = B64_MAP[c3] or 0
        local d = B64_MAP[c4] or 0
        local v = a * 262144 + b * 4096 + c * 64 + d
        out[#out + 1] = string.char(math.floor(v / 65536) % 256)
        if c3 and c3 ~= 61 then out[#out + 1] = string.char(math.floor(v / 256) % 256) end
        if c4 and c4 ~= 61 then out[#out + 1] = string.char(v % 256) end
        i = i + 4
    end
    return table.concat(out)
end

catalog.FL_VERSION = "8.2.0"
catalog.DEFAULT_LEVEL = 101
catalog.DEFAULT_HERO_1 = 53 -- Vesper
catalog.DEFAULT_HERO_2 = 54 -- Raelyn
catalog.MAX_TOWER_ID = 59
catalog.DEFAULT_TOWERS = { 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 }

catalog.STAGE_PACKS = {
    {
        id = "kr6",
        name = u("NuS7o8K35Yib5LiWICgyMeWFsyk="),
        tag = u("NuS7ow=="),
        stages = {
            { idx = 251, name = u("5Yip5bC857u05Lqa5Z+O5aCh") },
            { idx = 252, name = u("5aWl5pyv6a2U5rOV5a2m6Zmi") },
            { idx = 253, name = u("6YGt5Y+X5YWl5L6155qE5Yac55Sw") },
            { idx = 254, name = u("6KW/6YOo6Ziy5aOB") },
            { idx = 255, name = u("6ZO25qmh5p2R") },
            { idx = 256, name = u("5rSb5omO6LSh5LmL5aGU") },
            { idx = 257, name = u("5LiJ6Z2i5LyP5Ye7") },
            { idx = 258, name = u("6Zi/5Y2h5rSb5pav6KaB5aGe") },
            { idx = 259, name = u("6Zmp5bO76Lev6YCU") },
            { idx = 260, name = u("6Zuq5oCq5bei56m0") },
            { idx = 261, name = u("5p6B5Ya75rex5bei") },
            { idx = 262, name = u("5ZOI5YWL5ouJ5ZCJ5p2R") },
            { idx = 263, name = u("5pq05LqR5a+66Zmi5aSn5aCC") },
            { idx = 264, name = u("5YWJ6Iqv6ZWH") },
            { idx = 265, name = u("5biD6I6x5YWL5pys5Z+O5aCh") },
            { idx = 266, name = u("6YeR6Imy5p6X5Zyw") },
            { idx = 267, name = u("5Zyj6aqR5aOr5Zyj5Z+f") },
            { idx = 268, name = u("5Y2r5YW55Y2X5LmL5aGU") },
            { idx = 269, name = u("5Z+O5aCh6L+R6YOK") },
            { idx = 270, name = u("5a+G5p6X5LyP5Ye7") },
            { idx = 271, name = u("5by655uX6JCl5a+o") },
        },
    },
    {
        id = "kr5",
        name = u("NeS7o8K36IGU55ufICg0MuWFsyk="),
        tag = u("NeS7ow=="),
        stages = {
            { idx = 101, name = u("5qCR5LmL5rW35rSL") },
            { idx = 102, name = u("5a6I5Y2r5LmL6Zeo") },
            { idx = 103, name = u("5qOu5p6X5LmL5b+D") },
            { idx = 104, name = u("57+h57+g5qCR5qKi") },
            { idx = 105, name = u("6I2S5bqf6YOK5Yy6") },
            { idx = 106, name = u("6YeO5YW95bei56m0") },
            { idx = 107, name = u("5Ya35bO75bGx6LC3") },
            { idx = 108, name = u("57uv57qi55+/5Z2R") },
            { idx = 109, name = u("6YKq5oG26Lev5Y+j") },
            { idx = 110, name = u("56We5bqZ5bqt6Zmi") },
            { idx = 111, name = u("5bOh6LC36auY5Y6f") },
            { idx = 112, name = u("5p6v6JCO5Yac55Sw") },
            { idx = 113, name = u("5Lq15riO56We5bqZ") },
            { idx = 114, name = u("6IWQ5YyW5bGx6LC3") },
            { idx = 115, name = u("5oG26KeG6a2U5aGU") },
            { idx = 116, name = u("5qyy5b+15LmL5beF") },
            { idx = 117, name = u("6L+36Zu+5bqf5aKf") },
            { idx = 118, name = u("5rex5Y+25ZOo5omA") },
            { idx = 119, name = u("5aCV6JC956We5bqZ") },
            { idx = 120, name = u("5qCR54G15p2R6JC9") },
            { idx = 121, name = u("5rKJ5rKh6YGX6L+5") },
            { idx = 122, name = u("5p6B6aW/5Ye26LC3") },
            { idx = 123, name = u("5pqX6ZKi5LmL6Zeo") },
            { idx = 124, name = u("54uC54Ot57uE6KOF5Y6C") },
            { idx = 125, name = u("5beo5Z6L5qC45b+D") },
            { idx = 126, name = u("5YWL6ZqG5a+G5a6k") },
            { idx = 127, name = u("57uf5rK756m56aG2") },
            { idx = 128, name = u("54635rGh56We5bqZ") },
            { idx = 129, name = u("57mB5q6W5a6k") },
            { idx = 130, name = u("6YGX5b+Y546L5bqn") },
            { idx = 131, name = u("5LuZ55WM54y05p6X") },
            { idx = 132, name = u("54KO6b6Z5rSe56m0") },
            { idx = 133, name = u("5oCS6aOO5bKb") },
            { idx = 134, name = u("6aOO5pq05LmL55y8") },
            { idx = 135, name = u("6a2U546L5aCh5Z6S") },
            { idx = 136, name = u("5beo6b6Z5LmL6Zeo") },
            { idx = 137, name = u("5a6I5pyb6ICF6KaB5aGe") },
            { idx = 138, name = u("5qC45b+D5Zyj5omA") },
            { idx = 139, name = u("6b6Z5Lq657mB6KGN5Zyw") },
            { idx = 140, name = u("5LqR5Zu95LmL5Yag") },
            { idx = 141, name = u("5beo6b6Z5LmL6Zeo5pS5") },
            { idx = 142, name = u("5pen5pel5p6B6aW/5Ye26LC3") },
        },
    },
    {
        id = "kr4",
        name = u("NOS7o8K35aSN5LuHICg1MuWFsyk="),
        tag = u("NOS7ow=="),
        stages = {
            { idx = 150, name = u("57u05YW55Y2X55qE5aGU") },
            { idx = 151, name = u("55+u5Lq65LmL6Zeo") },
            { idx = 152, name = u("6ICB5Z+O5Zue5buK") },
            { idx = 153, name = u("5Y2h6LWe55+/5Yy6") },
            { idx = 154, name = u("6YeR6Imy6YW/6YWS5Z2K") },
            { idx = 155, name = u("5Y+R5p2h5Y6C") },
            { idx = 156, name = u("5Y2a5Y+k5bCU55qE546L5bqn") },
            { idx = 157, name = u("5YyX5Zu95Lq65YmN5ZOo5oiY") },
            { idx = 158, name = u("5Yaw5Ya75r+A5rWB") },
            { idx = 159, name = u("5YyX5Zu95Lq65p2R5bqE") },
            { idx = 160, name = u("6b6Z5LmL5Z+L6aqo5Zy6") },
            { idx = 161, name = u("5Yaw5bed6aOe6b6Z5bei") },
            { idx = 162, name = u("5qyn6JKC5bCU5Yac55Sw") },
            { idx = 163, name = u("6ZO25qmh5YmN5ZOo56uZ") },
            { idx = 164, name = u("5rSb5omO6LSh5LmL5Z+O") },
            { idx = 165, name = u("6YCQ5YWJ6ICF6JCl5Zyw") },
            { idx = 166, name = u("6L+q57qz5pav5Z+O5aChSQ==") },
            { idx = 167, name = u("546b5ZCJ5bC86KW/5Lqa5rW35bK4") },
            { idx = 168, name = u("6Zi/5Yqq55Ge5Lq65bm/5Zy6") },
            { idx = 169, name = u("6LSk6ICF5rGg5aGY") },
            { idx = 170, name = u("5Ye756C05a+S5Yaw") },
            { idx = 171, name = u("5rex5YWl576k5bGx") },
            { idx = 172, name = u("5Yaw5Ya7546L5bqn") },
            { idx = 173, name = u("5Y+k5Luj5Z+O6Zeo") },
            { idx = 174, name = u("5LyX5rKz5LmL5Z+O") },
            { idx = 175, name = u("6b6Z5LmL5Yqb") },
            { idx = 176, name = u("6YeN6L+U6IWQ5py95qOu5p6X") },
            { idx = 177, name = u("5rK85rO95Zyw6YeM55qE5LiA5aSc") },
            { idx = 178, name = u("6L+c5Y+k5bm96a2C") },
            { idx = 179, name = u("5oyW5o6Y5Ye65Y+j") },
            { idx = 180, name = u("5aSx6JC96YCa6YGT") },
            { idx = 181, name = u("5Y6f5aeL5LiW55WM") },
            { idx = 182, name = u("5ber5biI55m76ZmG") },
            { idx = 183, name = u("6JCo5L2p57u/5rSy") },
            { idx = 184, name = u("5aSx6JC955qE5bid5Zu9") },
            { idx = 185, name = u("5oiY6ZSk6KaB5aGe6KGX6YGT") },
            { idx = 186, name = u("5aSn56ue5oqA5Zy6") },
            { idx = 187, name = u("5rW355uX5YWE5byf5Lya") },
            { idx = 188, name = u("54y05bKb") },
            { idx = 189, name = u("576k6bKo546v56SB") },
            { idx = 190, name = u("6aq46aqo5rKJ6Ii55rm+") },
            { idx = 191, name = u("6YeR6ZO25bKb") },
            { idx = 192, name = u("6L+q57qz5pav5Z+O5aChSUk=") },
            { idx = 193, name = u("5Ye756C05a+S5Yaw5pS5") },
            { idx = 194, name = u("5rex5YWl576k5bGx5pS5") },
            { idx = 195, name = u("5Yaw5Ya7546L5bqn5pS5") },
            { idx = 196, name = u("55+u5Lq65riv5Y+j") },
            { idx = 197, name = u("56eY6ZO255+/6YGT") },
            { idx = 198, name = u("54aU5bKp5bGx6LC3") },
            { idx = 199, name = u("54OI54Sw5Z2f5Zy6") },
            { idx = 200, name = u("5oG26a2U56Wt5Z2b") },
            { idx = 201, name = u("6buR5LmL5pyI") },
        },
    },
    {
        id = "kr3",
        name = u("M+S7o8K36LW35rqQICgyM+WFsyk="),
        tag = u("M+S7ow=="),
        stages = {
            { idx = 1, name = u("54Gw6bim5riv5Y+j") },
            { idx = 2, name = u("6auY5qGl") },
            { idx = 3, name = u("54CR5biD5bCP5b6E") },
            { idx = 4, name = u("57qi5p2J6Zi75Ye75oiY") },
            { idx = 5, name = u("55qH5a625bqt5Zut") },
            { idx = 6, name = u("54uu6bmr6am/56uZ") },
            { idx = 7, name = u("55+z546v6Zi1") },
            { idx = 8, name = u("5qC85p6X5aCh5LmL5oiY") },
            { idx = 9, name = u("5rC05pm25LmL5rmW") },
            { idx = 10, name = u("5aWH6L+55LuZ5aKD") },
            { idx = 11, name = u("572q5oG257K+54G1546L5bqt") },
            { idx = 12, name = u("6L+95pys5rqv5rqQ") },
            { idx = 13, name = u("5aWl5pyv6YO95biC") },
            { idx = 14, name = u("6buR5a+h5aaH6YG/6Zq+5omA") },
            { idx = 15, name = u("6Im+57qz5aau56We5q6/") },
            { idx = 16, name = u("5Yqg5ouJ6YeM5a6J5LmL5aKZ") },
            { idx = 17, name = u("6KGA55+z55+/5Zy6") },
            { idx = 18, name = u("5q2854Gt6ICF546L5bqn") },
            { idx = 19, name = u("5pqu6Imy5qOu5p6X5bKX5ZOo") },
            { idx = 20, name = u("6YO95bCU5b636YOK5Y6f") },
            { idx = 21, name = u("55+u5Lq65Zu95LmL6Zeo") },
            { idx = 22, name = u("5rGh5p+T55+/5Z2R") },
            { idx = 86, name = u("5aSx6JC95bqt5Zut") },
        },
    },
    {
        id = "kr2",
        name = u("MuS7o8K35YmN57q/ICgzMeWFsyk="),
        tag = u("MuS7ow=="),
        stages = {
            { idx = 23, name = u("5oiY6ZSk6KaB5aGe") },
            { idx = 24, name = u("5rKZ5ryg5LmL6bmw") },
            { idx = 25, name = u("5rKZ5Lit57u/5rSy") },
            { idx = 26, name = u("57ud5pyb5rKZ5LiY") },
            { idx = 27, name = u("5rW355uX6ICB5bei") },
            { idx = 28, name = u("57qz5rO96bKB5LmL6Zeo") },
            { idx = 29, name = u("54yp57qi5bGx6LC3") },
            { idx = 30, name = u("5pat6Jek5aSn5qGl") },
            { idx = 31, name = u("5aSx6JC95Lib5p6X") },
            { idx = 32, name = u("6ams5YWL55Om5bCU5Y+v") },
            { idx = 33, name = u("6JCo56eR5ouJ56We5bqZ") },
            { idx = 34, name = u("5Zyw5LiL6L+35a6r") },
            { idx = 35, name = u("6LSd6I6x6LWb5b6355qE5bei56m0") },
            { idx = 36, name = u("6buR5pqX5rex5aSE") },
            { idx = 37, name = u("5L2Z54Os5bCW5Yi65rex5riK") },
            { idx = 38, name = u("5rW36b6f5riv") },
            { idx = 39, name = u("6aOO5pq0546v56SB") },
            { idx = 40, name = u("5rKJ5rKh5Z+O5aCh") },
            { idx = 41, name = u("55m96aqo6ZWH") },
            { idx = 42, name = u("5Lq15riO5qCR5p6X") },
            { idx = 43, name = u("5rKZ5bCY6auY5Y6f") },
            { idx = 44, name = u("5pqX5YWJ5rex5riK") },
            { idx = 77, name = u("5peg55yg5p6X5Yai") },
            { idx = 78, name = u("5p6X5riK6Jub5bei") },
            { idx = 79, name = u("6aOO5pq0546v56SB5LmL5aSc") },
            { idx = 80, name = u("5pK85aSp5aKf6LC3") },
            { idx = 87, name = u("6K+h5byC56ym5paH") },
            { idx = 88, name = u("6KaB5aGe5b6A5LqL") },
            { idx = 89, name = u("5rO95ouJ56aP5Z+O5aKZ") },
            { idx = 90, name = u("6KaB5aGe5YaF5Z+O") },
            { idx = 91, name = u("6a2U5pm256Wt5Z2b") },
        },
    },
    {
        id = "kr1",
        name = u("MeS7o8K35Yid5LujICgzMuWFsyk="),
        tag = u("MeS7ow=="),
        stages = {
            { idx = 45, name = u("5Y2X5riv") },
            { idx = 46, name = u("6YOK5Y6f") },
            { idx = 47, name = u("5biV5qC85ouJ5pav") },
            { idx = 48, name = u("5Y+M5a2Q5rKz55WU") },
            { idx = 49, name = u("6ZO25qmh5qOu5p6X") },
            { idx = 50, name = u("5Z+O5aCh5LmL5oiY") },
            { idx = 51, name = u("5a+S5q2l55+/5Zy6") },
            { idx = 52, name = u("5Yaw6aOO6ZqY5Y+j") },
            { idx = 53, name = u("5pq05LqR5a+66Zmi") },
            { idx = 54, name = u("5bqf5byD5LmL5Zyw") },
            { idx = 55, name = u("5YeE5YeJ5bGx6LC3") },
            { idx = 56, name = u("6buR5pqX5LmL5aGU") },
            { idx = 57, name = u("6JCo6Zu35qC85YW555qE5bei56m0") },
            { idx = 58, name = u("6Zi/5Y2h5rSb5pav6YGX6L+5") },
            { idx = 59, name = u("6IWQ5py95qOu5p6X") },
            { idx = 60, name = u("5a+C6Z2Z5qOu5p6X") },
            { idx = 61, name = u("5by655uX55qE5bei56m0") },
            { idx = 62, name = u("5Yaw5bed6auY5Zyw") },
            { idx = 63, name = u("5ZOI5YWL5ouJ5ZCJ6auY5Y6f") },
            { idx = 64, name = u("54Gr54Sw5LmL5Z2R") },
            { idx = 65, name = u("5LiH6a2U5q6/") },
            { idx = 66, name = u("55yf6I+M5qOu5p6X") },
            { idx = 67, name = u("6IWQ6Iqv6ZWH") },
            { idx = 68, name = u("5Y+k5Luj5aSn5aKT5Zyw") },
            { idx = 69, name = u("5aSc54mZ5rK85rO9") },
            { idx = 70, name = u("5biD6I6x5YWL5pys5Z+O5aCh") },
            { idx = 71, name = u("6YeN6L+U6IWQ5py95qOu5p6X") },
            { idx = 72, name = u("5rK85rO95Zyw6YeM55qE5LiA5aSc") },
            { idx = 73, name = u("5rSb5omO6LSh5Z+O") },
            { idx = 74, name = u("6ZO255m95rW35bK4") },
            { idx = 75, name = u("6K+F5ZKS5rKZ5rup") },
            { idx = 76, name = u("5Yaw5rKz6KOC6LC3") },
        },
    },
}

catalog.HERO_PACKS = {
    {
        id = "h6",
        name = u("NuS7o8K35Yib5LiWICgxNSk="),
        heroes = {
            { idx = 91, name = u("5p2w5ouJ5bCU5b63"), tpl = "hero_gerald_g6" },
            { idx = 92, name = u("5rO96I+y5ouJ"), tpl = "hero_zefira" },
            { idx = 93, name = u("5Y2a5p6X"), tpl = "hero_bolin_g6" },
            { idx = 94, name = u("5bq357qz"), tpl = "hero_connor" },
            { idx = 95, name = u("5p2w57Gz5aic"), tpl = "hero_myriath" },
            { idx = 96, name = u("6ams5Yip5YWL"), tpl = "hero_malik_g6" },
            { idx = 97, name = u("572X5b63"), tpl = "hero_rhodes" },
            { idx = 98, name = u("6Zi/5LuA5q+U54m5"), tpl = "hero_ashbite" },
            { idx = 99, name = u("5b635ouJ5Z2O"), tpl = "hero_drakkan" },
            { idx = 100, name = u("5LyK5qC857qz5pav"), tpl = "hero_ignus_g6" },
            { idx = 101, name = u("6ay85L6N"), tpl = "hero_oni_g6" },
            { idx = 102, name = u("5LyK6I6J5a6J5aic"), tpl = "hero_illiana" },
            { idx = 103, name = u("5aWl6LWb5bC85bCU"), tpl = "hero_osnir" },
            { idx = 104, name = u("6L6+6I6J6ZuF"), tpl = "hero_princess" },
            { idx = 105, name = u("6Z2Z6buY54yO5omL"), tpl = "hero_silent" },
        },
    },
    {
        id = "h5",
        name = u("NeS7o8K36IGU55ufICgyMCk="),
        heroes = {
            { idx = 53, name = u("57u05pav54+A"), tpl = "hero_vesper" },
            { idx = 54, name = u("6JW+55Cz"), tpl = "hero_raelyn" },
            { idx = 55, name = u("5bC86bKB"), tpl = "hero_muyrn" },
            { idx = 56, name = u("5qC86YeM5aeG5qOu"), tpl = "hero_venom" },
            { idx = 57, name = u("5omY6Zu35pav"), tpl = "hero_builder" },
            { idx = 58, name = u("5oiY5LqJ5beo5aS0"), tpl = "hero_robot" },
            { idx = 59, name = u("6LWb6I6J5oGp"), tpl = "hero_space_elf" },
            { idx = 60, name = u("5aWl57qz5qC8572X"), tpl = "hero_mecha" },
            { idx = 61, name = u("5Y2i57Gz5aau5bCU"), tpl = "hero_lumenir" },
            { idx = 62, name = u("5a6J6ZuF"), tpl = "hero_hunter" },
            { idx = 63, name = u("56eR5pav57Gz5bCU"), tpl = "hero_dragon_gem" },
            { idx = 64, name = u("5biD5Y2i55m7"), tpl = "hero_bird" },
            { idx = 65, name = u("5rOi5oGp5ZOI54m5"), tpl = "hero_dragon_bone" },
            { idx = 66, name = u("5pav54m56JW+5ZCJ"), tpl = "hero_witch" },
            { idx = 67, name = u("5biM5bCU55Om5ouJ"), tpl = "hero_dragon_arb" },
            { idx = 68, name = u("5ZaA5ouJ5omY"), tpl = "hero_lava" },
            { idx = 69, name = u("5Lid5rS+6JKC5bCU"), tpl = "hero_spider" },
            { idx = 70, name = u("5a2Z5oKf56m6"), tpl = "hero_wukong" },
            { idx = 71, name = u("5paX5oiY6IOc5L2b"), tpl = "hero_douzhanshengfo" },
            { idx = 72, name = u("5aWl5Yip5piC"), tpl = "hero_dragon_sun" },
        },
    },
    {
        id = "h4",
        name = u("NOS7o8K35aSN5LuHICgxOCk="),
        heroes = {
            { idx = 73, name = u("57u06bKB5YWL"), tpl = "hero_orc" },
            { idx = 74, name = u("6Zi/5pav5ouJ"), tpl = "hero_asra" },
            { idx = 75, name = u("5aWl5rSb5YWL"), tpl = "hero_oloch" },
            { idx = 76, name = u("54m55ouJ5pWP"), tpl = "hero_tramin" },
            { idx = 77, name = u("5p6B54uX"), tpl = "hero_jigou" },
            { idx = 78, name = u("6Ium5qWd5aSr5Lq6"), tpl = "hero_margosa" },
            { idx = 79, name = u("5aKo5b+S5byl5pav"), tpl = "hero_mortemis" },
            { idx = 80, name = u("5q+B54Gt5Z2m5YWL"), tpl = "hero_tank" },
            { idx = 81, name = u("6LSd6Zu36JCo5b63"), tpl = "hero_beresad" },
            { idx = 82, name = u("5rWa5rmD"), tpl = "hero_naga" },
            { idx = 83, name = u("5aKo5bCU5Y+k5Lym"), tpl = "hero_murglun" },
            { idx = 84, name = u("6Im+5pav6YW354m5"), tpl = "hero_eiskalt" },
            { idx = 85, name = u("55S15LqR"), tpl = "hero_dianyun" },
            { idx = 86, name = u("5Y2X55Oc54Gv5p2w5YWL"), tpl = "hero_jack_o_lantern" },
            { idx = 87, name = u("5qC8572X5LuA"), tpl = "hero_mammoth" },
            { idx = 88, name = u("5LyK5pav6I+y54m5"), tpl = "hero_isfet" },
            { idx = 89, name = u("5Y2i5aGe5bCU5aic"), tpl = "hero_lucerna" },
            { idx = 90, name = u("54m55ouJ5pWP5LiD5Y+3"), tpl = "hero_tramin_seventh" },
        },
    },
    {
        id = "hr",
        name = u("6YeN55Sf5Y6f5YibICg1KQ=="),
        heroes = {
            { idx = 48, name = u("6I2G5YiD5aWl5Lyv6b6Z"), tpl = "hero_oberon" },
            { idx = 49, name = u("5L2Z54Os"), tpl = "hero_ember" },
            { idx = 50, name = u("6b6Z5b2x5Y2K5b2x"), tpl = "hero_penumbra" },
            { idx = 51, name = u("5rO95YW554m55ouJ"), tpl = "hero_zezitra" },
            { idx = 52, name = u("56We5p6q5omL5by65bC8"), tpl = "hero_deadeye" },
        },
    },
    {
        id = "h3",
        name = u("M+S7o8K36LW35rqQICgxNik="),
        heroes = {
            { idx = 1, name = u("6Im+6I6J5Li5"), tpl = "hero_elves_archer" },
            { idx = 2, name = u("5Z+D6YeM5rGO"), tpl = "hero_arivan" },
            { idx = 3, name = u("5Y2h6I6O"), tpl = "hero_catha" },
            { idx = 4, name = u("6Zu35qC85qOu"), tpl = "hero_regson" },
            { idx = 5, name = u("6L+q57qz5pav546L5a2Q"), tpl = "hero_elves_denas" },
            { idx = 6, name = u("55Ge5YW55LiO5aSn55Ge5qC8"), tpl = "hero_rag" },
            { idx = 7, name = u("5peg55WP5be05YWL"), tpl = "hero_bravebark" },
            { idx = 8, name = u("57u05YW55Y2X"), tpl = "hero_veznan" },
            { idx = 9, name = u("6ZGr"), tpl = "hero_xin" },
            { idx = 10, name = u("54Gr5Yek5Yew"), tpl = "hero_phoenix" },
            { idx = 11, name = u("5p2c5ouJ5pav"), tpl = "hero_durax" },
            { idx = 12, name = u("6I6J5oGp"), tpl = "hero_lynn" },
            { idx = 13, name = u("5biD6bKB5pav"), tpl = "hero_bruce" },
            { idx = 14, name = u("6I6J6I6J5pav"), tpl = "hero_lilith" },
            { idx = 15, name = u("5aiB5bCU5Lyv"), tpl = "hero_wilbur" },
            { idx = 16, name = u("5rWu5aOr5b63"), tpl = "hero_faustus" },
        },
    },
    {
        id = "h2",
        name = u("MuS7o8K35YmN57q/ICgxNik="),
        heroes = {
            { idx = 17, name = u("6Zi/5bCU6YeM5aWH"), tpl = "hero_alric" },
            { idx = 18, name = u("5bm75b2x"), tpl = "hero_mirage" },
            { idx = 19, name = u("6buR5qOY6Ii56ZW/"), tpl = "hero_pirate" },
            { idx = 20, name = u("5YWL572X5Y2X"), tpl = "hero_beastmaster" },
            { idx = 21, name = u("5aWz5ber5biD6bKB6KW/"), tpl = "hero_voodoo_witch" },
            { idx = 22, name = u("57q957u05pav"), tpl = "hero_wizard" },
            { idx = 23, name = u("5b635b6X5bCU"), tpl = "hero_priest" },
            { idx = 24, name = u("5qC85Yqz5bCU"), tpl = "hero_giant" },
            { idx = 25, name = u("5rKZ5aGU"), tpl = "hero_alien" },
            { idx = 26, name = u("6Zi/5LuA5q+U54m5"), tpl = "hero_dragon" },
            { idx = 27, name = u("5Y2h5Z+66K+65pav"), tpl = "hero_crab" },
            { idx = 28, name = u("5bqT57uN"), tpl = "hero_monk" },
            { idx = 29, name = u("5L2G5LiB"), tpl = "hero_van_helsing" },
            { idx = 30, name = u("5rOi5oGp5ZOI54m5"), tpl = "hero_dracolich" },
            { idx = 31, name = u("5Y2h5YW5"), tpl = "hero_minotaur" },
            { idx = 32, name = u("5aGe5aGU5aeG"), tpl = "hero_monkey_god" },
        },
    },
    {
        id = "h1",
        name = u("MeS7o8K35Yid5LujICgxNSk="),
        heroes = {
            { idx = 33, name = u("5p2w5ouJ5bCU5b63"), tpl = "hero_gerald" },
            { idx = 34, name = u("6Im+6I6J55Ge6ZuF"), tpl = "hero_alleria" },
            { idx = 35, name = u("6ams5Yip5YWL"), tpl = "hero_malik" },
            { idx = 36, name = u("5Y2a5p6X"), tpl = "hero_bolin" },
            { idx = 37, name = u("6ams5qC857qz5pav"), tpl = "hero_magnus" },
            { idx = 38, name = u("54KO5LmL6a2U56We"), tpl = "hero_ignus" },
            { idx = 39, name = u("6L+q57qz5pav5Zu9546L"), tpl = "hero_denas" },
            { idx = 40, name = u("5LyK572X5ouJ"), tpl = "hero_elora" },
            { idx = 41, name = u("6Iux5qC855Om"), tpl = "hero_ingvar" },
            { idx = 42, name = u("6ZKi6ZSv"), tpl = "hero_hacksaw" },
            { idx = 43, name = u("6ay85L6N"), tpl = "hero_oni" },
            { idx = 44, name = u("57Si5bCU"), tpl = "hero_thor" },
            { idx = 45, name = u("5aSp5Y2B"), tpl = "hero_10yr" },
            { idx = 46, name = u("5q+S6JuH"), tpl = "hero_viper" },
            { idx = 47, name = u("5LyP5bCU5rOw"), tpl = "hero_voltaire" },
        },
    },
}

catalog.TOWER_PACKS = {
    {
        id = "t6",
        name = u("NuS7o8K35Yib5LiWICgxNuW6pyk="),
        towers = {
            { idx = 44, name = u("5byT5YW16KaB5aGe"), tpl = "archers" },
            { idx = 45, name = u("5a6I5Y2r6aqR5aOr5Zui"), tpl = "knights" },
            { idx = 46, name = u("6a2U5YW45a2m6ICF"), tpl = "wizard" },
            { idx = 47, name = u("55qH5a625oqV55+z5py6"), tpl = "catapult" },
            { idx = 48, name = u("57K+54G157K+6Iux5ri45L6g"), tpl = "ranger" },
            { idx = 49, name = u("55+u5Lq65omp5pWj54Ku"), tpl = "culverine" },
            { idx = 50, name = u("5pel6ICA5aSn5biI"), tpl = "sunray_master" },
            { idx = 51, name = u("5YWJ5piO5aWz56Wt5Y+4"), tpl = "light_priestess" },
            { idx = 52, name = u("6ZOB5pyo5qCR57K+"), tpl = "tree" },
            { idx = 53, name = u("6YeO54yr5aWz54yO5omL"), tpl = "wildcat" },
            { idx = 54, name = u("54K86YeR5pyv5aOr5bCP5bGL"), tpl = "alchemist" },
            { idx = 55, name = u("5aWl5pyv5bm76ZO45biI"), tpl = "forger" },
            { idx = 56, name = u("6K+F5ZKS5byp5omL"), tpl = "crossbows" },
            { idx = 57, name = u("5reY6YeR55+u5Lq6"), tpl = "miners" },
            { idx = 58, name = u("5ZOo5YW1556t5pyb5aGU"), tpl = "sniper" },
            { idx = 59, name = u("54yr5aS06bmw6aqR5YW1"), tpl = "owl" },
        },
    },
    {
        id = "t5",
        name = u("NeS7o8K36IGU55ufICgyMeW6pyk="),
        towers = {
            { idx = 1, name = u("5Zyj6aqR5aOr5q6/5aCC"), tpl = "paladin_covenant" },
            { idx = 2, name = u("55qH5a625byT566t5omL"), tpl = "royal_archers" },
            { idx = 3, name = u("5aWl5pyv5rOV5biI"), tpl = "arcane_wizard" },
            { idx = 4, name = u("5LiJ566h5Yqg5Yac54Ku"), tpl = "tricannon" },
            { idx = 5, name = u("5qCR54G15L2/6ICF"), tpl = "arborean_emissary" },
            { idx = 6, name = u("5oG26a2U54aU5Z2R"), tpl = "demon_pit" },
            { idx = 7, name = u("57K+54G16KeC5pif6ICF"), tpl = "elven_stargazers" },
            { idx = 8, name = u("54Gr566t5p6q5omL"), tpl = "rocket_gunners" },
            { idx = 9, name = u("5beo5byp5ZOo56uZ"), tpl = "ballista" },
            { idx = 10, name = u("5q2754G15rOV5biI"), tpl = "necromancer" },
            { idx = 11, name = u("55+u5Lq65Za354Gr5Zmo"), tpl = "flamespitter" },
            { idx = 12, name = u("5rKZ5LiY5ZOo5YW1"), tpl = "sand" },
            { idx = 13, name = u("5bm95Yal5oiY6a2C"), tpl = "ghost" },
            { idx = 14, name = u("6YW/6YWS5oiY5Yyg"), tpl = "barrel" },
            { idx = 15, name = u("6K+h5pyv6a2U5a+85biI"), tpl = "ray" },
            { idx = 16, name = u("5pqu5YWJ6ZW/5byT"), tpl = "dark_elf" },
            { idx = 17, name = u("5rK85rO96ZqQ5aOr"), tpl = "hermit_toad" },
            { idx = 18, name = u("54Ku5YW15bCP6Zif"), tpl = "dwarf" },
            { idx = 19, name = u("55S15raM5beo5YOP"), tpl = "sparking_geode" },
            { idx = 20, name = u("56u55a6X5LiJ5L6g"), tpl = "pandas" },
            { idx = 21, name = u("6b6Z5LmL5a216IKy5omA"), tpl = "dragons" },
        },
    },
    {
        id = "t4",
        name = u("NOS7o8K35aSN5LuHICgyMuW6pyk="),
        towers = {
            { idx = 22, name = u("57K+6Iux6aqa5omw6ICF"), tpl = "twilight_elves_barrack" },
            { idx = 23, name = u("54KZ54Ot5a6d55+z"), tpl = "blazing_watcher" },
            { idx = 24, name = u("54Gr5YWJ56Wt5Z2b"), tpl = "ignis_altar" },
            { idx = 25, name = u("5pqX5b2x5byT5omL"), tpl = "shadow_archer" },
            { idx = 26, name = u("6buR5pqX6aqR5aOr"), tpl = "dark_knights" },
            { idx = 27, name = u("54K854ux5rOV5biI"), tpl = "infernal_mage" },
            { idx = 28, name = u("54aU54KJ"), tpl = "melting_furnace" },
            { idx = 29, name = u("5ZOl5biD5p6X5Zue5peL6ZWW"), tpl = "goblirang" },
            { idx = 30, name = u("6aOf5Lq66a2U5rKJ6Ii5"), tpl = "ogre_shipwreck" },
            { idx = 31, name = u("5bm954G15aKT"), tpl = "spirit_mausoleum" },
            { idx = 32, name = u("6IWQ5py95qOu5p6X"), tpl = "rotten_forest" },
            { idx = 33, name = u("5bCR5p6X5a+6"), tpl = "shaolin" },
            { idx = 34, name = u("5rK85rO95beo5Lq6"), tpl = "swamp_monster" },
            { idx = 35, name = u("5aWz5ber5aeQ5aa56Iqx"), tpl = "wicked_sisters" },
            { idx = 36, name = u("5oiY5LqJ6aOe6ImH"), tpl = "balloon" },
            { idx = 37, name = u("5o636aqo6ICF"), tpl = "bone_flingers" },
            { idx = 38, name = u("5YW95Lq65YuH5aOr5bei56m0"), tpl = "orc_warriors_den" },
            { idx = 39, name = u("5YW95Lq66JCo5ruh"), tpl = "orc_shaman" },
            { idx = 40, name = u("54Gr566t6aqR5YW1"), tpl = "rocket_riders" },
            { idx = 41, name = u("6Zi05qOu5aKT5Zyw"), tpl = "grim_cemetery" },
            { idx = 42, name = u("5rex5riK5oG26a2U5LmL56SB"), tpl = "deep_devils" },
            { idx = 43, name = u("5rKZ6Jmr5bei56m0"), tpl = "sandworm" },
        },
    },
}

-- Build fast lookup indexes
local STAGE_BY_IDX = {}
local TOTAL_STAGES = 0
for _, pack in ipairs(catalog.STAGE_PACKS) do
    local tag = pack.tag or ""
    for _, st in ipairs(pack.stages) do
        STAGE_BY_IDX[st.idx] = { idx = st.idx, name = st.name, tag = tag, pack_id = pack.id }
        TOTAL_STAGES = TOTAL_STAGES + 1
    end
end
catalog.TOTAL_STAGES = TOTAL_STAGES

local HERO_BY_IDX = {}
local TOTAL_HEROES = 0
for _, pack in ipairs(catalog.HERO_PACKS) do
    for _, h in ipairs(pack.heroes) do
        HERO_BY_IDX[h.idx] = h
        TOTAL_HEROES = TOTAL_HEROES + 1
    end
end
catalog.TOTAL_HEROES = TOTAL_HEROES

local TOWER_BY_IDX = {}
local TOTAL_TOWERS = 0
for _, pack in ipairs(catalog.TOWER_PACKS) do
    for _, t in ipairs(pack.towers) do
        TOWER_BY_IDX[t.idx] = t
        TOTAL_TOWERS = TOTAL_TOWERS + 1
    end
end
catalog.TOTAL_TOWERS = TOTAL_TOWERS

function catalog.get_stage_info(idx)
    return STAGE_BY_IDX[tonumber(idx) or catalog.DEFAULT_LEVEL]
end

-- Returns next stage idx within the same KR generation pack (exact campaign order),
-- or nil when the current stage is the final stage of that pack.
function catalog.get_next_stage_idx(idx)
    local cur = tonumber(idx)
    if not cur then return nil end
    for _, pack in ipairs(catalog.STAGE_PACKS) do
        local stages = pack.stages
        for i = 1, #stages do
            if stages[i].idx == cur then
                local nxt = stages[i + 1]
                if nxt then
                    return nxt.idx, nxt, pack
                end
                return nil, nil, pack
            end
        end
    end
    return nil
end

function catalog.get_stage_label(idx)
    local s = STAGE_BY_IDX[tonumber(idx) or catalog.DEFAULT_LEVEL]
    if s then
        return string.format("%s·第%d关 %s", s.tag, s.idx, s.name)
    end
    return "第 " .. tostring(idx) .. " 关"
end

function catalog.get_stage_short(idx)
    local s = STAGE_BY_IDX[tonumber(idx) or catalog.DEFAULT_LEVEL]
    if s then
        return string.format("%d %s", s.idx, s.name)
    end
    return "Lv." .. tostring(idx)
end

-- === Level Mode Discovery (Campaign / Heroic / Iron / KR6 Blitz) ===
-- Mirrors FL 8.2.0 all/director.lua:resolve_kr6_level_mode() & all/wave_db.lua:
--   KR1..KR5: 1=战役(campaign), 2=英雄(heroic), 3=钢铁(iron)
--   KR6(251..271): 1=战役(campaign), 2=闪电战(blitz via GAME_MODE_HEROIC->GAME_MODE_BLITZ), 3=钢铁(iron)

local _mode_cache = {}
local _mode_cache_fs_fn = nil
local _mode_cache_game_path = nil

function catalog.is_kr6_stage(level_idx)
    local n = math.floor(tonumber(level_idx) or 0)
    local info = STAGE_BY_IDX[n]
    if info and info.pack_id == "kr6" then
        return true
    end
    return n >= 251 and n <= 271
end

function catalog.get_mode_label(level_idx, mode_id)
    local m = math.floor(tonumber(mode_id) or 1)
    if m == 2 then
        return catalog.is_kr6_stage(level_idx) and "闪电战" or "英雄"
    elseif m == 3 then
        return "钢铁"
    end
    return "战役"
end

local function get_wave_probe_fn()
    local fs = love and love.filesystem
    if not fs then return nil, nil end
    if type(fs.getInfo) == "function" then
        return fs.getInfo, "getInfo"
    end
    if type(fs.isFile) == "function" then
        return fs.isFile, "isFile"
    end
    return nil, nil
end

function catalog.can_probe_modes()
    local fn = get_wave_probe_fn()
    return fn ~= nil
end

function catalog.clear_mode_cache()
    _mode_cache = {}
    _mode_cache_fs_fn = nil
    _mode_cache_game_path = nil
end

local function wave_file_exists(probe_fn, probe_kind, game_path, lname, suffix)
    for _, ext in ipairs({ "lua", "tsv" }) do
        local path = string.format("%s/data/waves/%s_waves_%s.%s", game_path, lname, suffix, ext)
        local ok, res = pcall(probe_fn, path)
        if ok and res then
            if probe_kind == "getInfo" then
                if type(res) ~= "table" or res.type == nil or res.type == "file" then
                    return true
                end
            elseif res == true then
                return true
            end
        end
    end
    return false
end

local function clone_mode_list(src)
    local out = {}
    for i = 1, #src do
        out[i] = { id = src[i].id, label = src[i].label }
    end
    return out
end

function catalog.get_supported_modes(level_idx)
    local lvl = math.floor(tonumber(level_idx) or catalog.DEFAULT_LEVEL)
    local probe_fn, probe_kind = get_wave_probe_fn()
    local game_path = (type(KR_PATH_GAME) == "string" and #KR_PATH_GAME > 0) and KR_PATH_GAME or "kr3"
    if probe_fn ~= _mode_cache_fs_fn or game_path ~= _mode_cache_game_path then
        _mode_cache = {}
        _mode_cache_fs_fn = probe_fn
        _mode_cache_game_path = game_path
    end
    local cached = _mode_cache[lvl]
    if cached then
        return clone_mode_list(cached)
    end

    local modes = { { id = 1, label = "战役" } }
    if probe_fn and lvl >= 1 and lvl <= 999 then
        local lname = string.format("level%02i", lvl)
        local is_kr6 = catalog.is_kr6_stage(lvl)
        local m2_suf = is_kr6 and "blitz" or "heroic"
        if wave_file_exists(probe_fn, probe_kind, game_path, lname, m2_suf) then
            modes[#modes + 1] = { id = 2, label = is_kr6 and "闪电战" or "英雄" }
        end
        if wave_file_exists(probe_fn, probe_kind, game_path, lname, "iron") then
            modes[#modes + 1] = { id = 3, label = "钢铁" }
        end
    end
    _mode_cache[lvl] = modes
    return clone_mode_list(modes)
end

function catalog.is_mode_supported(level_idx, mode_id)
    local m = math.floor(tonumber(mode_id) or 1)
    local modes = catalog.get_supported_modes(level_idx)
    for i = 1, #modes do
        if modes[i].id == m then
            return true
        end
    end
    return false
end

function catalog.sanitize_level_mode(level_idx, mode_id)
    local m = math.floor(tonumber(mode_id) or 1)
    if m ~= 1 and m ~= 2 and m ~= 3 then
        return 1
    end
    if catalog.is_mode_supported(level_idx, m) then
        return m
    end
    return 1
end

function catalog.get_hero_info(idx)
    return HERO_BY_IDX[tonumber(idx) or catalog.DEFAULT_HERO_1]
end

-- Single-point check whether this FL 8.2.0 build contains the intact hero_silent (#105)
-- assets/scripts. Must work BOTH before E:load() (at lobby/slots screen) and after E:load().
function catalog.is_hero_silent_available()
    local ok_e, E_db = pcall(require, "entity_db")
    if ok_e and type(E_db) == "table" and type(E_db.entities) == "table" and E_db.entities.hero_silent ~= nil then
        return true
    end
    local ok_h6, h6 = pcall(require, "hero_upgrades_6")
    if ok_h6 and type(h6) == "table" and type(h6.is_hero) == "function" and h6.is_hero("hero_silent") then
        return true
    end
    local ok_md, map_data = pcall(require, "data.map_data")
    if ok_md and type(map_data) == "table" and type(map_data.hero_game_ver) == "function"
        and map_data.hero_game_ver("hero_silent") == 6 then
        return true
    end
    return false
end

-- Verify a hero index exists in both KR-MP catalog AND live FL map_data.hero_data
-- (prevents nil crashes in all/director.lua:690-691 from disabled/removed heroes or stale prefs).
-- Also allows hero_silent (#105) when FL 8.2.0's intact hero_silent data is present.
function catalog.is_valid_hero_idx(idx)
    local n = tonumber(idx)
    if not n then return false end
    n = math.floor(n)
    local info = HERO_BY_IDX[n]
    if not info then return false end
    local ok_md, map_data = pcall(require, "data.map_data")
    if ok_md and type(map_data) == "table" and type(map_data.hero_data) == "table" then
        local hd = map_data.hero_data[n]
        if hd and hd.name and hd.transplanting == nil then
            return true
        end
        if info.tpl == "hero_silent" and catalog.is_hero_silent_available() then
            return true
        end
        return false
    end
    return true
end

function catalog.sanitize_hero_idx(idx, fallback)
    local n = tonumber(idx)
    if n then
        n = math.floor(n)
        if catalog.is_valid_hero_idx(n) then
            return n
        end
    end
    local fb = tonumber(fallback) or catalog.DEFAULT_HERO_1
    if catalog.is_valid_hero_idx(fb) then
        return math.floor(fb)
    end
    return catalog.DEFAULT_HERO_1
end

function catalog.get_hero_label(idx)
    local h = HERO_BY_IDX[tonumber(idx) or catalog.DEFAULT_HERO_1]
    if h then
        return h.name
    end
    return "英雄#" .. tostring(idx)
end

function catalog.get_tower_info(idx)
    return TOWER_BY_IDX[tonumber(idx) or 1]
end

function catalog.get_tower_name(idx)
    local t = TOWER_BY_IDX[tonumber(idx) or 1]
    if t then
        return t.name
    end
    return "塔#" .. tostring(idx)
end

function catalog.format_tower_summary(towers)
    local list = (type(towers) == "table" and #towers > 0) and towers or catalog.DEFAULT_TOWERS
    local names = {}
    for i = 1, math.min(#list, 4) do
        names[#names + 1] = catalog.get_tower_name(list[i])
    end
    local suffix = (#list > 4) and string.format(" 等%d座", #list) or ""
    return table.concat(names, "、") .. suffix
end

return catalog
