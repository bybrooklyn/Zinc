//! A name as it is and as another program wrote it: an é is one character, or an e and its mark.
//! macOS makes the second for files that its own programs name, and people and models type the first.
const std = @import("std");

/// Each letter without its mark, and with it.
const Row = struct { mark: u21, pairs: []const u8 };
const table = [_]Row{
    .{ .mark = 0x300, .pairs = "AÀEÈIÌOÒUÙaàeèiìoòuùÜǛüǜNǸnǹЕЀИЍеѐиѝĒḔēḕŌṐōṑWẀwẁÂẦâầĂẰăằÊỀêềÔỒôồƠỜơờƯỪưừYỲyỳἀἂἁἃἈἊἉἋἐἒἑἓἘἚἙἛἠἢἡἣἨἪἩἫἰἲἱἳἸἺἹἻὀὂὁὃὈὊὉὋὐὒὑὓὙὛὠὢὡὣὨὪὩὫαὰεὲηὴιὶοὸυὺωὼΑᾺΕῈΗῊ᾿῍ϊῒΙῚ῾῝ϋῢΥῪ¨῭ΟῸΩῺ" },
    .{ .mark = 0x301, .pairs = "AÁEÉIÍOÓUÚYÝaáeéiíoóuúyýCĆcćLĹlĺNŃnńRŔrŕSŚsśZŹzźÜǗüǘGǴgǵÅǺåǻÆǼæǽØǾøǿ¨΅ΑΆΕΈΗΉΙΊΟΌΥΎΩΏϊΐαάεέηήιίϋΰοόυύωώϒϓГЃКЌгѓкќÇḈçḉĒḖēḗÏḮïḯKḰkḱMḾmḿÕṌõṍŌṒōṓPṔpṕŨṸũṹWẂwẃÂẤâấĂẮăắÊẾêếÔỐôốƠỚơớƯỨưứἀἄἁἅἈἌἉἍἐἔἑἕἘἜἙἝἠἤἡἥἨἬἩἭἰἴἱἵἸἼἹἽὀὄὁὅὈὌὉὍὐὔὑὕὙὝὠὤὡὥὨὬὩὭ᾿῎῾῞" },
    .{ .mark = 0x302, .pairs = "AÂEÊIÎOÔUÛaâeêiîoôuûCĈcĉGĜgĝHĤhĥJĴjĵSŜsŝWŴwŵYŶyŷZẐzẑẠẬạậẸỆẹệỌỘọộ" },
    .{ .mark = 0x303, .pairs = "AÃNÑOÕaãnñoõIĨiĩUŨuũVṼvṽÂẪâẫĂẴăẵEẼeẽÊỄêễÔỖôỗƠỠơỡƯỮưữYỸyỹ" },
    .{ .mark = 0x304, .pairs = "AĀaāEĒeēIĪiīOŌoōUŪuūÜǕüǖÄǞäǟȦǠȧǡÆǢæǣǪǬǫǭÖȪöȫÕȬõȭȮȰȯȱYȲyȳИӢиӣУӮуӯGḠgḡḶḸḷḹṚṜṛṝαᾱΑᾹιῑΙῙυῡΥῩ" },
    .{ .mark = 0x306, .pairs = "AĂaăEĔeĕGĞgğIĬiĭOŎoŏUŬuŭУЎИЙийуўЖӁжӂАӐаӑЕӖеӗȨḜȩḝẠẶạặαᾰΑᾸιῐΙῘυῠΥῨ" },
    .{ .mark = 0x307, .pairs = "CĊcċEĖeėGĠgġIİZŻzżAȦaȧOȮoȯBḂbḃDḊdḋFḞfḟHḢhḣMṀmṁNṄnṅPṖpṗRṘrṙSṠsṡŚṤśṥŠṦšṧṢṨṣṩTṪtṫWẆwẇXẊxẋYẎyẏſẛ" },
    .{ .mark = 0x308, .pairs = "AÄEËIÏOÖUÜaäeëiïoöuüyÿYŸΙΪΥΫιϊυϋϒϔЕЁІЇеёіїАӒаӓӘӚәӛЖӜжӝЗӞзӟИӤиӥОӦоӧӨӪөӫЭӬэӭУӰуӱЧӴчӵЫӸыӹHḦhḧÕṎõṏŪṺūṻWẄwẅXẌxẍtẗ" },
    .{ .mark = 0x309, .pairs = "AẢaảÂẨâẩĂẲăẳEẺeẻÊỂêểIỈiỉOỎoỏÔỔôổƠỞơởUỦuủƯỬưửYỶyỷ" },
    .{ .mark = 0x30a, .pairs = "AÅaåUŮuůwẘyẙ" },
    .{ .mark = 0x30b, .pairs = "OŐoőUŰuűУӲуӳ" },
    .{ .mark = 0x30c, .pairs = "CČcčDĎdďEĚeěLĽlľNŇnňRŘrřSŠsšTŤtťZŽzžAǍaǎIǏiǐOǑoǒUǓuǔÜǙüǚGǦgǧKǨkǩƷǮʒǯjǰHȞhȟ" },
    .{ .mark = 0x30f, .pairs = "AȀaȁEȄeȅIȈiȉOȌoȍRȐrȑUȔuȕѴѶѵѷ" },
    .{ .mark = 0x311, .pairs = "AȂaȃEȆeȇIȊiȋOȎoȏRȒrȓUȖuȗ" },
    .{ .mark = 0x313, .pairs = "αἀΑἈεἐΕἘηἠΗἨιἰΙἸοὀΟὈυὐωὠΩὨρῤ" },
    .{ .mark = 0x314, .pairs = "αἁΑἉεἑΕἙηἡΗἩιἱΙἹοὁΟὉυὑΥὙωὡΩὩρῥΡῬ" },
    .{ .mark = 0x31b, .pairs = "OƠoơUƯuư" },
    .{ .mark = 0x323, .pairs = "BḄbḅDḌdḍHḤhḥKḲkḳLḶlḷMṂmṃNṆnṇRṚrṛSṢsṣTṬtṭVṾvṿWẈwẉZẒzẓAẠaạEẸeẹIỊiịOỌoọƠỢơợUỤuụƯỰưựYỴyỵ" },
    .{ .mark = 0x324, .pairs = "UṲuṳ" },
    .{ .mark = 0x325, .pairs = "AḀaḁ" },
    .{ .mark = 0x326, .pairs = "SȘsșTȚtț" },
    .{ .mark = 0x327, .pairs = "CÇcçGĢgģKĶkķLĻlļNŅnņRŖrŗSŞsşTŢtţEȨeȩDḐdḑHḨhḩ" },
    .{ .mark = 0x328, .pairs = "AĄaąEĘeęIĮiįUŲuųOǪoǫ" },
    .{ .mark = 0x32d, .pairs = "DḒdḓEḘeḙLḼlḽNṊnṋTṰtṱUṶuṷ" },
    .{ .mark = 0x32e, .pairs = "HḪhḫ" },
    .{ .mark = 0x330, .pairs = "EḚeḛIḬiḭUṴuṵ" },
    .{ .mark = 0x331, .pairs = "BḆbḇDḎdḏKḴkḵLḺlḻNṈnṉRṞrṟTṮtṯZẔzẕhẖ" },
    .{ .mark = 0x342, .pairs = "ἀἆἁἇἈἎἉἏἠἦἡἧἨἮἩἯἰἶἱἷἸἾἹἿὐὖὑὗὙὟὠὦὡὧὨὮὩὯαᾶ¨῁ηῆ᾿῏ιῖϊῗ῾῟υῦϋῧωῶ" },
    .{ .mark = 0x345, .pairs = "ἀᾀἁᾁἂᾂἃᾃἄᾄἅᾅἆᾆἇᾇἈᾈἉᾉἊᾊἋᾋἌᾌἍᾍἎᾎἏᾏἠᾐἡᾑἢᾒἣᾓἤᾔἥᾕἦᾖἧᾗἨᾘἩᾙἪᾚἫᾛἬᾜἭᾝἮᾞἯᾟὠᾠὡᾡὢᾢὣᾣὤᾤὥᾥὦᾦὧᾧὨᾨὩᾩὪᾪὫᾫὬᾬὭᾭὮᾮὯᾯὰᾲαᾳάᾴᾶᾷΑᾼὴῂηῃήῄῆῇΗῌὼῲωῳώῴῶῷΩῼ" },
    .{ .mark = 0x3099, .pairs = "かがきぎくぐけげこごさざしじすずせぜそぞただちぢつづてでとどはばひびふぶへべほぼうゔゝゞカガキギクグケゲコゴサザシジスズセゼソゾタダチヂツヅテデトドハバヒビフブヘベホボウヴワヷヰヸヱヹヲヺヽヾ" },
    .{ .mark = 0x309a, .pairs = "はぱひぴふぷへぺほぽハパヒピフプヘペホポ" },
};

const Pair = struct { whole: u21, base: u21, mark: u21 };
const all = blk: {
    @setEvalBranchQuota(200_000);
    var n: usize = 0;
    for (table) |r| n += std.unicode.utf8CountCodepoints(r.pairs) catch unreachable;
    var l: [n / 2]Pair = undefined;
    var i: usize = 0;
    for (table) |r| {
        var it = std.unicode.Utf8View.initComptime(r.pairs).iterator();
        while (it.nextCodepoint()) |base| : (i += 1) l[i] = .{ .whole = it.nextCodepoint().?, .base = base, .mark = r.mark };
    }
    break :blk l;
};

pub fn plain(s: []const u8) bool {
    for (s) |c| if (c >= 0x80) return false;
    return true;
}

/// `s` with each mark on its own, in `buf`; null: there is no room, or it is no UTF-8.
pub fn apart(buf: []u8, s: []const u8) ?[]const u8 {
    var n: usize = 0;
    var it = (std.unicode.Utf8View.init(s) catch return null).iterator();
    while (it.nextCodepoint()) |c| put(buf, &n, c) catch return null;
    return buf[0..n];
}

fn put(buf: []u8, n: *usize, c: u21) error{NoRoom}!void {
    if (c >= 0xac00 and c < 0xac00 + 11172) { // Hangul: two or three parts each
        const i = c - 0xac00;
        try put(buf, n, 0x1100 + i / 588);
        try put(buf, n, 0x1161 + i % 588 / 28);
        if (i % 28 > 0) try put(buf, n, 0x11a7 + i % 28);
        return;
    }
    if (c >= 0xc0) for (all) |p| if (p.whole == c) {
        try put(buf, n, p.base); // (it can have a mark of its own)
        return put(buf, n, p.mark);
    };
    if (buf.len - n.* < 4) return error.NoRoom;
    n.* += std.unicode.utf8Encode(c, buf[n.*..]) catch unreachable;
}

test "letters: with their marks apart both ways to write a name are the same" {
    var a: [128]u8 = undefined;
    var b: [128]u8 = undefined;
    for ([_][2][]const u8{ .{ "café", "cafe\u{301}" }, .{ "Ünï.txt", "U\u{308}ni\u{308}.txt" }, .{ "ế ậ", "e\u{302}\u{301} a\u{323}\u{302}" }, .{ "が й ά", "か\u{3099} и\u{306} α\u{301}" }, .{ "한글", "\u{1112}\u{1161}\u{11ab}\u{1100}\u{1173}\u{11af}" } }) |x| {
        try std.testing.expectEqualStrings(x[1], apart(&a, x[0]).?);
        try std.testing.expectEqualStrings(x[1], apart(&b, x[1]).?);
    }
    try std.testing.expectEqualStrings("ß 日本 😀", apart(&a, "ß 日本 😀").?); // what has no mark stays
    try std.testing.expect(plain("a-b.c") and !plain("é"));
    try std.testing.expect(apart(a[0..3], "abcd") == null and apart(&a, "\xff") == null);
}
