// Which cell -dequeueReusableCellWithIdentifier: gives a row (device). An app of the era
// takes what is not a row's kind out of the cell it is given and puts nothing back, and
// its rows alternate: what it shows goes by the order the cells come back in.
//   fw.cellreuse.<what>
// Every cell is numbered as it is made. A line lists, row by row, the number of the cell
// each row in view has: `made`, first of all; `reload` and `reload.again`, after
// -reloadData; `relaid`, after one laid out by the next turn; `fewer`, with six rows in
// place of ten, and `more`, with the ten again; `kinds`, the odd rows of another kind,
// `kinds.reload`, and `kinds.no`, all of one again; `scrolled`, four rows down, `back`,
// and `back.reload`; `one`, after -reloadRowsAtIndexPaths: of the fourth; `three`, of the
// third to the fifth; `gone`, the third row deleted; `come`, one put in its place;
// `source`, the data source given again, and `source.reload`; `named`, a registered class
// asked for with the index path, `named.reload`, `named.fewer` and `named.more`.

#import <UIKit/UIKit.h>

#import "fw_common.h"

@interface ReuseRows : NSObject <UITableViewDataSource, UITableViewDelegate>
@property(nonatomic) NSInteger rows;
@property(nonatomic) NSInteger made;
@property(nonatomic) BOOL kinds, named;
@property(nonatomic, strong) NSMutableArray *asked;
@end
@implementation ReuseRows
- (NSInteger)tableView:(UITableView *)t numberOfRowsInSection:(NSInteger)s {
    return self.rows;
}
- (CGFloat)tableView:(UITableView *)t heightForRowAtIndexPath:(NSIndexPath *)p {
    return 40;
}
- (UITableViewCell *)tableView:(UITableView *)t cellForRowAtIndexPath:(NSIndexPath *)p {
    NSString *kind = self.kinds && p.row % 2 ? @"odd" : @"cell";
    UITableViewCell *cell = self.named ? [t dequeueReusableCellWithIdentifier:@"named" forIndexPath:p]
                                       : [t dequeueReusableCellWithIdentifier:kind];
    if (self.named && !cell.tag) cell.tag = 100 + self.made++;
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:kind];
        cell.tag = 100 + self.made++;
    }
    [self.asked addObject:[NSString stringWithFormat:@"%ld", (long)p.row]];
    return cell;
}
@end

static UIWindow *reuseWindow;
static UITableView *reuseTable;
static ReuseRows *reuseRows;

static void reuseSay(DPCase *c, NSString *what) {
    NSString *line = [@"fw.cellreuse." stringByAppendingString:what];
    [reuseTable layoutIfNeeded];
    FWTry(c, line.UTF8String, ^{
        NSMutableArray *has = [NSMutableArray array];
        for (NSIndexPath *p in [reuseTable.indexPathsForVisibleRows sortedArrayUsingSelector:@selector(compare:)])
            [has addObject:[NSString stringWithFormat:@"%ld:%ld", (long)p.row,
                                                      (long)[reuseTable cellForRowAtIndexPath:p].tag - 100]];
        DPReport(c, line.UTF8String, NO, nil,
                 DPJObject(@"rows", DPJStr([has componentsJoinedByString:@" "]), @"asked",
                           DPJStr([reuseRows.asked componentsJoinedByString:@" "]), @"made", DPJInt(reuseRows.made), nil));
        [reuseRows.asked removeAllObjects];
    });
}

DP_CASE(fw_cell_reuse, device) {
    reuseWindow = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    reuseRows = [[ReuseRows alloc] init];
    reuseRows.rows = 10;
    reuseRows.asked = [NSMutableArray array];
    reuseTable = [[UITableView alloc] initWithFrame:CGRectMake(0, 20, 320, 400) style:UITableViewStylePlain];
    reuseTable.dataSource = reuseRows;
    reuseTable.delegate = reuseRows;
    [reuseWindow addSubview:reuseTable];
    reuseWindow.hidden = NO;
    reuseSay(c, @"made");
    [reuseTable reloadData];
    reuseSay(c, @"reload");
    [reuseTable reloadData];
    reuseSay(c, @"reload.again");
    [reuseTable reloadData];
    DPAfter(c, 0.3, ^{
        reuseSay(c, @"relaid");
        reuseRows.rows = 6;
        [reuseTable reloadData];
        reuseSay(c, @"fewer");
        reuseRows.rows = 10;
        [reuseTable reloadData];
        reuseSay(c, @"more");
        reuseRows.kinds = YES;
        [reuseTable reloadData];
        reuseSay(c, @"kinds");
        [reuseTable reloadData];
        reuseSay(c, @"kinds.reload");
        reuseRows.kinds = NO;
        [reuseTable reloadData];
        reuseSay(c, @"kinds.no");
        reuseRows.rows = 30;
        [reuseTable reloadData];
        [reuseTable layoutIfNeeded];
        [reuseRows.asked removeAllObjects];
        reuseTable.contentOffset = CGPointMake(0, 160);
        reuseSay(c, @"scrolled");
        reuseTable.contentOffset = CGPointZero;
        reuseSay(c, @"back");
        [reuseTable reloadData];
        reuseSay(c, @"back.reload");
        [reuseTable reloadRowsAtIndexPaths:@[ [NSIndexPath indexPathForRow:3 inSection:0] ]
                          withRowAnimation:UITableViewRowAnimationNone];
    });
    DPAfter(c, 1.0, ^{
        reuseSay(c, @"one");
        NSMutableArray *three = [NSMutableArray array];
        for (int i = 2; i < 5; i++) [three addObject:[NSIndexPath indexPathForRow:i inSection:0]];
        [reuseTable reloadRowsAtIndexPaths:three withRowAnimation:UITableViewRowAnimationNone];
    });
    DPAfter(c, 1.7, ^{
        reuseSay(c, @"three");
        reuseRows.rows = 29;
        [reuseTable deleteRowsAtIndexPaths:@[ [NSIndexPath indexPathForRow:2 inSection:0] ]
                          withRowAnimation:UITableViewRowAnimationNone];
    });
    DPAfter(c, 2.4, ^{
        reuseSay(c, @"gone");
        reuseRows.rows = 30;
        [reuseTable insertRowsAtIndexPaths:@[ [NSIndexPath indexPathForRow:2 inSection:0] ]
                          withRowAnimation:UITableViewRowAnimationNone];
    });
    DPAfter(c, 3.1, ^{
        reuseSay(c, @"come");
        reuseTable.dataSource = nil;
        reuseTable.dataSource = reuseRows;
        reuseSay(c, @"source");
        reuseRows.rows = 10;
        [reuseTable reloadData];
        reuseSay(c, @"source.reload");
        if ([reuseTable respondsToSelector:@selector(registerClass:forCellReuseIdentifier:)]) {
            [reuseTable registerClass:[UITableViewCell class] forCellReuseIdentifier:@"named"];
            reuseRows.named = YES;
            [reuseTable reloadData];
            reuseSay(c, @"named");
            [reuseTable reloadData];
            reuseSay(c, @"named.reload");
            reuseRows.rows = 6;
            [reuseTable reloadData];
            reuseSay(c, @"named.fewer");
            reuseRows.rows = 10;
            [reuseTable reloadData];
            reuseSay(c, @"named.more");
        }
        reuseWindow.hidden = YES;
        reuseWindow = nil;
        reuseTable = nil;
        reuseRows = nil;
    });
}
