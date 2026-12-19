//
//  QSInterfaceControllerTests.m
//  Quicksilver Tests
//

#import <XCTest/XCTest.h>
#import "QSInterfaceController.h"
#import "QSController.h"
#import "QSObject.h"
#import "QSObjectCell.h"
#import "QSObject_FileHandling.h"
#import "QSSearchObjectView.h"
#import "QSPreferenceKeys.h"
#import "QSAction.h"
#import "QSCommand.h"
#import "QSLibrarian.h"

// Test-only declarations for the worker seam and for waiting until a cancelled
// worker's main-thread completion has drained. No catalog or plugin timing is used.
@interface QSSearchObjectView (QSInteractiveSearchTesting)
- (BOOL)usesInteractiveSearch;
- (NSUInteger)interactiveCatalogRevision;
- (NSMutableString *)partialString;
- (NSMutableArray *)rankInteractiveQuery:(NSString *)query inSet:(NSArray *)candidates
                              operation:(NSOperation *)operation;
@property (nonatomic, readonly) NSOperation *activeSearch;
@end

@interface QSObjectCell (QSInteractiveSearchTesting)
- (NSAttributedString *)attributedTitleForObject:(QSObject *)object withFrame:(NSRect)frame inView:(NSView *)view;
@end

@interface QSRecordingSearchCell : QSObjectCell
@property (nonatomic, strong) NSAttributedString *drawnTitle;
@property (nonatomic, strong) QSObject *drawnIconObject;
@end

@implementation QSRecordingSearchCell
- (NSAttributedString *)attributedTitleForObject:(QSObject *)object withFrame:(NSRect)frame inView:(NSView *)view {
    self.drawnTitle = [super attributedTitleForObject:object withFrame:frame inView:view];
    return self.drawnTitle;
}
- (void)drawIconForObject:(QSObject *)object withFrame:(NSRect)frame inView:(NSView *)view {
    self.drawnIconObject = object;
}
@end

@interface QSControlledSearchJob : NSObject
@property (nonatomic, strong) QSObject *result;
@property (nonatomic, strong) XCTestExpectation *started;
@property (nonatomic, strong) NSOperation *operation;
@property (nonatomic, copy) NSArray *candidates;
@property (nonatomic, strong) dispatch_semaphore_t releaseGate;
@end

@implementation QSControlledSearchJob
@end

@interface QSControlledSearchView : QSSearchObjectView
@property (nonatomic, strong) NSMutableDictionary<NSString *, QSControlledSearchJob *> *jobs;
@property (nonatomic, strong) NSMutableArray<NSString *> *startedQueries;
@property (nonatomic, strong) NSMutableArray<QSObject *> *publishedObjects;
@property (nonatomic, strong) QSObject *testSelectedObject;
@property (atomic) NSUInteger testRankingRevision;
@property (nonatomic, weak) XCTestCase *testCase;
@property (nonatomic, weak) QSInterfaceController *testController;
- (void)simulateIdleBeforeNextKey;
- (void)failTest:(NSString *)message;
@end

@implementation QSControlledSearchView

- (instancetype)initWithFrame:(NSRect)frame {
    if ((self = [super initWithFrame:frame])) {
        // Initialize the input state without loading result-window UI or observing
        // the live interface. Submission, cancellation and publication use real code.
        partialString = [NSMutableString string];
        historyArray = [NSMutableArray array];
        parentStack = [NSMutableArray array];
        searchMode = SearchFilterAll;
        validSearch = YES;
        allowNonActions = YES;
        allowText = YES;
        _jobs = [NSMutableDictionary dictionary];
        _startedQueries = [NSMutableArray array];
        _publishedObjects = [NSMutableArray array];
        _testRankingRevision = 1;
    }
    return self;
}

- (BOOL)usesInteractiveSearch { return YES; }
- (NSUInteger)interactiveCatalogRevision { return self.testRankingRevision; }
- (void)simulateIdleBeforeNextKey { lastTime = NSProcessInfo.processInfo.systemUptime - 2; }

- (NSMutableArray *)rankInteractiveQuery:(NSString *)query inSet:(NSArray *)candidates
                              operation:(NSOperation *)operation {
    if (NSThread.isMainThread) [self failTest:@"Ranking must leave the AppKit thread free"];
    QSControlledSearchJob *job;
    @synchronized (self) {
        [self.startedQueries addObject:query];
        job = self.jobs[query];
        job.operation = operation;
        job.candidates = candidates;
    }
    if (!job) [self failTest:@"Only the newest waiting query should reach the worker"];
    [job.started fulfill];
    if (!job) return [NSMutableArray array];
    long timedOut = dispatch_semaphore_wait(job.releaseGate, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
    if (timedOut) [self failTest:@"The test must release every held worker"];
    // Deliberately return a stale value even when cancelled. The real completion
    // guard must reject it instead of relying on a cooperative ranker alone.
    return job.result ? [NSMutableArray arrayWithObject:job.result] : [NSMutableArray array];
}

- (void)setResultArray:(NSMutableArray *)array {
    if (!NSThread.isMainThread) [self failTest:@"Results must only publish on the AppKit thread"];
    [super setResultArray:array];
    if (array.firstObject) [self.publishedObjects addObject:array.firstObject];
}

// Keep selection inside the fixture, avoiding live SearchObjectChanged observers.
- (void)selectObjectValue:(id)object {
    self.testSelectedObject = object;
    self.cell.representedObject = object;
}
- (id)objectValue { return self.testSelectedObject; }
- (QSInterfaceController *)controller { return self.testController ?: [super controller]; }

- (void)failTest:(NSString *)message {
    [self.testCase recordFailureWithDescription:message inFile:@(__FILE__) atLine:__LINE__ expected:YES];
}

@end

@interface QSInterfaceController (QSInteractiveCommandTesting)
- (QSCommand *)commandForCurrentSelection;
- (void)performExecuteAction:(QSAction *)action argumentCount:(NSInteger)argumentCount
                        cont:(BOOL)cont encapsulate:(BOOL)encapsulate;
@end

@interface QSControlledSearchController : QSInterfaceController
@property (nonatomic, strong) NSMutableArray<QSCommand *> *preparedCommands;
- (instancetype)initWithDirectView:(QSControlledSearchView *)view action:(QSAction *)action;
@end

@implementation QSControlledSearchController

- (instancetype)initWithDirectView:(QSControlledSearchView *)view action:(QSAction *)action {
    if ((self = [super initWithWindow:nil])) {
        // Isolate this controller from catalog/application notifications. The
        // inherited executeCommand gate and command snapshot code remain active.
        [NSNotificationCenter.defaultCenter removeObserver:self];
        dSelector = view;
        QSControlledSearchView *actionView = [[QSControlledSearchView alloc] initWithFrame:NSZeroRect];
        actionView.testSelectedObject = action;
        aSelector = actionView;
        iSelector = [[QSControlledSearchView alloc] initWithFrame:NSZeroRect];
        _preparedCommands = [NSMutableArray array];
        view.testController = self;
    }
    return self;
}

- (void)performExecuteAction:(QSAction *)action argumentCount:(NSInteger)argumentCount
                        cont:(BOOL)cont encapsulate:(BOOL)encapsulate {
    // Record the real prepared selection at the execution boundary without
    // invoking plugins or adding synthetic commands to the user's history.
    QSCommand *command = [self commandForCurrentSelection];
    if (command) [self.preparedCommands addObject:command];
}

@end

@interface QSInteractiveSearchTests : XCTestCase
@property (nonatomic, strong) QSControlledSearchView *view;
@property (nonatomic, strong) id savedSearchDelay;
@property (nonatomic, strong) id savedResetDelay;
@end

@implementation QSInteractiveSearchTests

- (void)setUp {
    [super setUp];
    XCTAssertTrue(NSThread.isMainThread);
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    self.savedSearchDelay = [defaults objectForKey:kSearchDelay];
    self.savedResetDelay = [defaults objectForKey:kResetDelay];
    [defaults setDouble:0 forKey:kSearchDelay];
    [defaults setDouble:0 forKey:kResetDelay];
    self.view = [[QSControlledSearchView alloc] initWithFrame:NSMakeRect(0, 0, 200, 80)];
    self.view.testCase = self;
}

- (void)tearDown {
    [self.view invalidateInteractiveSearch];
    @synchronized (self.view) {
        for (QSControlledSearchJob *job in self.view.jobs.allValues) dispatch_semaphore_signal(job.releaseGate);
    }
    [self waitForViewToSettle];
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    if (self.savedSearchDelay) [defaults setObject:self.savedSearchDelay forKey:kSearchDelay];
    else [defaults removeObjectForKey:kSearchDelay];
    if (self.savedResetDelay) [defaults setObject:self.savedResetDelay forKey:kResetDelay];
    else [defaults removeObjectForKey:kResetDelay];
    self.view = nil;
    [super tearDown];
}

- (QSControlledSearchJob *)holdQuery:(NSString *)query result:(NSString *)result {
    QSControlledSearchJob *job = [[QSControlledSearchJob alloc] init];
    job.result = result ? [QSObject objectWithString:result] : nil;
    job.started = [self expectationWithDescription:[@"ranking starts: " stringByAppendingString:query]];
    job.releaseGate = dispatch_semaphore_create(0);
    @synchronized (self.view) { self.view.jobs[query] = job; }
    return job;
}

- (void)typeCharacter:(NSString *)character {
    unsigned short keyCode = [character isEqualToString:@"\r"] ? 36 :
        ([character isEqualToString:@"b"] ? 11 : ([character isEqualToString:@"c"] ? 8 : 0));
    NSEvent *event = [NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint modifierFlags:0
        timestamp:NSProcessInfo.processInfo.systemUptime windowNumber:0 context:nil characters:character
        charactersIgnoringModifiers:character isARepeat:NO keyCode:keyCode];
    [self.view keyDown:event];
}

- (void)waitForViewToSettle {
    NSPredicate *settled = [NSPredicate predicateWithBlock:^BOOL(id object, NSDictionary *bindings) {
        return !self.view.interactiveSearchPending && self.view.activeSearch == nil;
    }];
    XCTNSPredicateExpectation *expectation = [[XCTNSPredicateExpectation alloc] initWithPredicate:settled object:nil];
    XCTAssertEqual([XCTWaiter waitForExpectations:@[expectation] timeout:3], XCTWaiterResultCompleted);
}

- (void)drawSearchCell:(QSRecordingSearchCell *)cell {
    cell.drawnTitle = nil;
    cell.drawnIconObject = nil;
    NSImage *frame = [NSImage imageWithSize:self.view.bounds.size flipped:self.view.isFlipped drawingHandler:^BOOL(NSRect bounds) {
        [cell drawInteriorWithFrame:bounds inView:self.view];
        return YES;
    }];
    XCTAssertNotNil(frame.TIFFRepresentation);
}

- (NSIndexSet *)highlightedLettersInTitle:(NSAttributedString *)title {
    NSMutableIndexSet *letters = [NSMutableIndexSet indexSet];
    [title enumerateAttribute:NSUnderlineStyleAttributeName inRange:NSMakeRange(0, title.length)
                      options:0 usingBlock:^(NSNumber *underline, NSRange range, BOOL *stop) {
        if (underline.integerValue) [letters addIndexesInRange:range];
    }];
    return letters;
}

- (void)testRefiningSearchKeepsTheDisplayedResultAndUpdatesItsHighlights {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    id savedUnderline = [defaults objectForKey:kQSTextMatchedUnderline];
    [defaults setBool:YES forKey:kQSTextMatchedUnderline];
    @try {
        QSRecordingSearchCell *cell = [[QSRecordingSearchCell alloc] initTextCell:@""];
        [cell setImagePosition:NSImageLeft];
        self.view.cell = cell;
        QSControlledSearchJob *initial = [self holdQuery:@"dsk" result:@"Desktop"];
        [initial.result setDetails:@"Current result details"];
        QSControlledSearchJob *refinement = [self holdQuery:@"dskt" result:nil];
        refinement.result = initial.result;
        QSControlledSearchJob *replacement = [self holdQuery:@"dsktx" result:@"Desktop Text"];

        [self.view insertText:@"dsk"];
        [self waitForExpectations:@[initial.started] timeout:2];
        dispatch_semaphore_signal(initial.releaseGate);
        [self waitForViewToSettle];
        [self drawSearchCell:cell];
        NSString *desktopTitle = @"Desktop\nCurrent result details";
        NSMutableIndexSet *expectedLetters = [NSMutableIndexSet indexSetWithIndex:0];
        [expectedLetters addIndexesInRange:NSMakeRange(2, 2)];
        XCTAssertEqualObjects(cell.drawnTitle.string, desktopTitle);
        XCTAssertEqualObjects([self highlightedLettersInTitle:cell.drawnTitle], expectedLetters);

        [self.view insertText:@"t"];
        [self waitForExpectations:@[refinement.started] timeout:2];
        [self drawSearchCell:cell];
        XCTAssertEqualObjects(cell.drawnTitle.string, desktopTitle);
        XCTAssertEqual(cell.drawnIconObject, initial.result);
        [expectedLetters addIndex:4];
        XCTAssertEqualObjects([self highlightedLettersInTitle:cell.drawnTitle], expectedLetters);
        XCTAssertEqualObjects(self.view.matchedString, @"dsk");
        XCTAssertTrue(self.view.interactiveResultsStale);
        NSAttributedString *preview = cell.drawnTitle;

        dispatch_semaphore_signal(refinement.releaseGate);
        [self waitForViewToSettle];
        [self drawSearchCell:cell];
        XCTAssertEqualObjects(cell.drawnTitle, preview);

        [self.view insertText:@"x"];
        [self waitForExpectations:@[replacement.started] timeout:2];
        [self drawSearchCell:cell];
        XCTAssertEqualObjects(cell.drawnTitle, preview);
        XCTAssertEqual(cell.drawnIconObject, initial.result);
        dispatch_semaphore_signal(replacement.releaseGate);
        [self waitForViewToSettle];
        [self drawSearchCell:cell];
        XCTAssertTrue([cell.drawnTitle.string hasPrefix:@"Desktop Text"]);
        XCTAssertEqual(cell.drawnIconObject, replacement.result);
    } @finally {
        if (savedUnderline) [defaults setObject:savedUnderline forKey:kQSTextMatchedUnderline];
        else [defaults removeObjectForKey:kQSTextMatchedUnderline];
    }
}

- (void)testInputAndHeartbeatProgressWhileOnlyTheLatestQueryPublishes {
    QSControlledSearchJob *first = [self holdQuery:@"a" result:@"stale"];
    QSControlledSearchJob *latest = [self holdQuery:@"abc" result:@"latest"];
    [self typeCharacter:@"a"];
    [self waitForExpectations:@[first.started] timeout:2];
    XCTAssertEqualObjects(self.view.pendingSearchDisplayString, @"a");
    XCTAssertEqualObjects(self.view.accessibilityValue, @"a");

    XCTestExpectation *inputHandled = [self expectationWithDescription:@"input and main queue heartbeat while worker is held"];
    dispatch_async(dispatch_get_main_queue(), ^{
        [self typeCharacter:@"b"];
        [self typeCharacter:@"c"];
        XCTAssertEqualObjects(self.view.searchString, @"abc");
        XCTAssertEqualObjects(self.view.pendingSearchDisplayString, @"abc");
        XCTAssertEqualObjects(self.view.accessibilityValue, @"abc");
        XCTAssertTrue(self.view.interactiveSearchPending);
        XCTAssertTrue(self.view.interactiveResultsStale);
        XCTAssertTrue(first.operation.cancelled);
        XCTAssertEqual(self.view.publishedObjects.count, 0U);
        [inputHandled fulfill];
    });
    [self waitForExpectations:@[inputHandled] timeout:2];
    // Neither the input callbacks nor the main heartbeat depended on this release.
    dispatch_semaphore_signal(first.releaseGate);
    [self waitForExpectations:@[latest.started] timeout:2];
    XCTAssertEqual(self.view.publishedObjects.count, 0U, @"Cancelled results must never publish");
    @synchronized (self.view) { XCTAssertEqualObjects(self.view.startedQueries, (@[@"a", @"abc"])); }
    dispatch_semaphore_signal(latest.releaseGate);
    [self waitForViewToSettle];
    XCTAssertEqualObjects(self.view.resultArray, (@[latest.result]));
    XCTAssertEqualObjects(self.view.publishedObjects, (@[latest.result]));
    XCTAssertFalse(self.view.interactiveResultsStale);
    XCTAssertNil(self.view.pendingSearchDisplayString, @"Accepted results restore normal object drawing");
}

- (void)testDeferredExecutionRunsOnceUsingTheSettledResults {
    QSControlledSearchJob *job = [self holdQuery:@"a" result:@"current"];
    [self typeCharacter:@"a"];
    [self waitForExpectations:@[job.started] timeout:2];
    __block NSUInteger executions = 0;
    XCTAssertTrue([self.view deferUntilSearchSettles:^{
        ++executions;
        XCTAssertEqualObjects(self.view.resultArray.firstObject, job.result);
        XCTAssertFalse(self.view.interactiveSearchPending);
    } execution:YES]);
    XCTAssertTrue([self.view deferUntilSearchSettles:^{ ++executions; } execution:YES]);
    XCTAssertEqual(executions, 0U, @"Return must not execute the previous selection");
    dispatch_semaphore_signal(job.releaseGate);
    [self waitForViewToSettle];
    XCTAssertEqual(executions, 1U, @"Repeated Return while pending must execute at most once");
}

- (void)testReturnUsesControllerGateAndPreparesOnlyTheCurrentCommand {
    [NSUserDefaults.standardUserDefaults setDouble:5 forKey:kSearchDelay];
    QSAction *action = [QSAction actionWithDictionary:@{}];
    [action setArgumentCount:1];
    QSControlledSearchController *controller = [[QSControlledSearchController alloc]
        initWithDirectView:self.view action:action];
    self.view.testSelectedObject = [QSObject objectWithString:@"previous direct object"];
    QSControlledSearchJob *job = [self holdQuery:@"a" result:@"settled direct object"];
    [self typeCharacter:@"a"];
    XCTAssertTrue(self.view.interactiveSearchPending);
    XCTAssertNil(self.view.activeSearch, @"The configured debounce has not expired");
    [self typeCharacter:@"\r"];
    [self typeCharacter:@"\r"];
    [self waitForExpectations:@[job.started] timeout:2];
    XCTAssertEqual(controller.preparedCommands.count, 0U,
        @"The common controller route must not prepare the previous selection");
    dispatch_semaphore_signal(job.releaseGate);
    [self waitForViewToSettle];
    XCTAssertEqual(controller.preparedCommands.count, 1U);
    XCTAssertEqualObjects(controller.preparedCommands.firstObject.dObject, job.result);
    XCTAssertEqual(controller.preparedCommands.firstObject.aObject, action);
}

- (void)testNewInputCancelsDeferredExecutionForThePreviousQuery {
    QSControlledSearchJob *first = [self holdQuery:@"a" result:@"old"];
    QSControlledSearchJob *latest = [self holdQuery:@"ab" result:@"new"];
    [self typeCharacter:@"a"];
    [self waitForExpectations:@[first.started] timeout:2];
    __block BOOL executed = NO;
    [self.view deferUntilSearchSettles:^{ executed = YES; } execution:YES];
    [self typeCharacter:@"b"];
    dispatch_semaphore_signal(first.releaseGate);
    [self waitForExpectations:@[latest.started] timeout:2];
    dispatch_semaphore_signal(latest.releaseGate);
    [self waitForViewToSettle];
    XCTAssertFalse(executed, @"An intent for an older query must not execute a new selection");
    XCTAssertEqualObjects(self.view.publishedObjects, (@[latest.result]));
}

- (void)testChangingSourceRejectsAnOutstandingCompletionAndExecution {
    QSControlledSearchJob *job = [self holdQuery:@"a" result:@"obsolete catalog match"];
    [self typeCharacter:@"a"];
    [self waitForExpectations:@[job.started] timeout:2];
    __block BOOL executed = NO;
    [self.view deferUntilSearchSettles:^{ executed = YES; } execution:YES];
    NSUInteger generation = self.view.interactiveSearchGeneration;
    self.view.sourceArray = @[[QSObject objectWithString:@"new browsing source"]];
    XCTAssertGreaterThan(self.view.interactiveSearchGeneration, generation);
    XCTAssertTrue(job.operation.cancelled);
    XCTAssertNil(self.view.pendingSearchDisplayString, @"Changing the source cancels the query echo override");
    dispatch_semaphore_signal(job.releaseGate);
    [self waitForViewToSettle];
    XCTAssertEqual(self.view.publishedObjects.count, 0U);
    XCTAssertFalse(executed);
}

- (void)testFilterRetryKeepsItsExplicitSourceAndAllowsUnregisteredObjects {
    [self.view setSearchMode:SearchFilter];
    QSControlledSearchJob *initial = [self holdQuery:@"a" result:@"initial"];
    QSObject *scopedObject = [QSObject objectWithString:@"anonymous source match"];
    [scopedObject setIdentifier:nil];
    self.view.sourceArray = @[scopedObject];
    [self typeCharacter:@"a"];
    [self waitForExpectations:@[initial.started] timeout:2];
    XCTAssertEqualObjects(initial.candidates, self.view.sourceArray);

    QSControlledSearchJob *retry = [self holdQuery:@"a" result:nil];
    retry.result = scopedObject;
    self.view.testRankingRevision++;
    dispatch_semaphore_signal(initial.releaseGate);
    [self waitForExpectations:@[retry.started] timeout:2];
    XCTAssertEqualObjects(retry.candidates, self.view.sourceArray);

    self.view.testRankingRevision++;
    __block BOOL ran = NO;
    [self.view deferUntilSearchSettles:^{ ran = YES; } execution:YES];
    dispatch_semaphore_signal(retry.releaseGate);
    [self waitForViewToSettle];
    XCTAssertTrue(ran, @"An explicit source may contain objects outside the catalog");
    XCTAssertEqual(self.view.objectValue, scopedObject);
}

- (void)testCatalogRemovalDuringRetryBlocksQueuedAndLaterReturn {
    QSAction *action = [QSAction actionWithDictionary:@{}];
    [action setArgumentCount:1];
    QSControlledSearchController *controller = [[QSControlledSearchController alloc]
        initWithDirectView:self.view action:action];
    QSControlledSearchJob *initial = [self holdQuery:@"a" result:@"catalog result"];
    NSString *identifier = NSUUID.UUID.UUIDString;
    [initial.result setIdentifier:identifier];
    QSLibrarian *librarian = QSLibrarian.sharedInstance;
    XCTAssertTrue([librarian isCurrentCatalogObject:initial.result]);
    @try {
        [self typeCharacter:@"a"];
        [self waitForExpectations:@[initial.started] timeout:2];
        [self typeCharacter:@"\r"];

        self.view.testRankingRevision++;
        QSControlledSearchJob *retry = [self holdQuery:@"a" result:nil];
        retry.result = initial.result;
        dispatch_semaphore_signal(initial.releaseGate);
        [self waitForExpectations:@[retry.started] timeout:2];
        [librarian removeObjectWithIdentifier:identifier];
        self.view.testRankingRevision++;
        dispatch_semaphore_signal(retry.releaseGate);
        [self waitForViewToSettle];

        XCTAssertEqual(self.view.objectValue, initial.result, @"The final snapshot can still be displayed");
        XCTAssertEqual(controller.preparedCommands.count, 0U, @"A queued Return cannot execute a removed object");
        [self.view invalidateInteractiveSearch];
        [self typeCharacter:@"\r"];
        XCTAssertEqual(controller.preparedCommands.count, 0U, @"A later Return also requires current catalog membership");
        XCTAssertNil([controller commandForCurrentSelection]);
    } @finally {
        [librarian removeObjectWithIdentifier:identifier];
    }
}

- (void)testReturnAfterAnIdlePausePreservesThePendingQuery {
    QSControlledSearchJob *job = [self holdQuery:@"a" result:@"current"];
    [self typeCharacter:@"a"];
    [self waitForExpectations:@[job.started] timeout:2];
    [NSUserDefaults.standardUserDefaults setDouble:0.1 forKey:kResetDelay];
    [self.view simulateIdleBeforeNextKey];
    [self typeCharacter:@"\r"];
    XCTAssertEqualObjects(self.view.searchString, @"a");
    XCTAssertEqualObjects([self.view partialString], @"a");
    XCTAssertTrue(self.view.interactiveSearchPending);
    XCTAssertFalse(job.operation.cancelled, @"Return after a pause must still refer to the outstanding query");
    dispatch_semaphore_signal(job.releaseGate);
    [self waitForViewToSettle];
    XCTAssertEqualObjects(self.view.publishedObjects, (@[job.result]));
}

- (void)testNoMatchesCannotExecuteThePreviousSelection {
    QSObject *previous = [QSObject objectWithString:@"previous selection"];
    self.view.resultArray = [NSMutableArray arrayWithObject:previous];
    [self.view.publishedObjects removeAllObjects];
    QSControlledSearchJob *job = [self holdQuery:@"a" result:nil];
    [self typeCharacter:@"a"];
    [self waitForExpectations:@[job.started] timeout:2];
    __block BOOL executed = NO;
    [self.view deferUntilSearchSettles:^{ executed = YES; } execution:YES];
    dispatch_semaphore_signal(job.releaseGate);
    [self waitForViewToSettle];
    XCTAssertFalse(executed);
    XCTAssertTrue(self.view.interactiveResultsStale);
    XCTAssertTrue([self.view deferUntilSearchSettles:^{ executed = YES; } execution:YES]);
    XCTAssertFalse(executed, @"A visible previous row must remain unavailable after no matches");
    XCTAssertEqual(self.view.publishedObjects.count, 0U);
}

@end

@interface QSInterfaceControllerTests : XCTestCase
@end

@implementation QSInterfaceControllerTests

- (void)setUp {
    [super setUp];
    // Reset action and indirect panes between tests to prevent pollution.
    // Do NOT clear dSelector — that destroys its result/source arrays which
    // are populated from the catalog and needed for search-based tests.
    QSInterfaceController *i = [(QSController *)[NSApp delegate] interfaceController];
    [i clearObjectView:[i aSelector]];
    [i clearObjectView:[i iSelector]];
}

- (void)testFirstPaneFilterAndSnapUseBackgroundSearch {
    QSSearchObjectView *view = [(QSController *)NSApp.delegate interfaceController].dSelector;
    QSBasicObject *savedSelection = view.objectValue;
    NSMutableArray *savedResults = view.resultArray;
    NSArray *savedSource = view.sourceArray;
    QSSearchMode savedMode = view.searchMode;
    QSObject *alpha = [QSObject objectWithString:@"Alpha Sample"];
    QSObject *bravo = [QSObject objectWithString:@"Bravo Sample"];
    NSArray *objects = @[alpha, bravo];
    @try {
        [view clearSearch];
        view.sourceArray = objects;
        view.resultArray = [objects mutableCopy];
        [view setSearchMode:SearchFilter];
        [view insertText:@"bravo"];
        XCTAssertTrue(view.interactiveSearchPending);
        [self waitForExpectations:@[[self keyValueObservingExpectationForObject:view
            keyPath:@"interactiveSearchPending" expectedValue:@NO]] timeout:3];
        XCTAssertEqual(view.objectValue, bravo);
        XCTAssertEqual(view.resultArray.count, 1U);

        NSMutableArray *snapRows = [objects mutableCopy];
        view.resultArray = snapRows;
        [view selectIndex:0];
        [view setSearchMode:SearchSnap];
        [view performSearchFor:@"bravo" from:self];
        XCTAssertTrue(view.interactiveSearchPending);
        [self waitForExpectations:@[[self keyValueObservingExpectationForObject:view
            keyPath:@"interactiveSearchPending" expectedValue:@NO]] timeout:3];
        XCTAssertEqual(view.objectValue, bravo);
        XCTAssertEqual(view.resultArray, snapRows);
    } @finally {
        [view clearSearch];
        [view setObjectValue:savedSelection];
        [view setSearchMode:savedMode];
        view.sourceArray = savedSource;
        view.resultArray = savedResults;
    }
}

/// Wait for pending QSGCDAsync + QSGCDMainAsync operations to complete
- (void)waitForAsyncUpdates {
    XCTestExpectation *exp = [self expectationWithDescription:@"async updates"];
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        dispatch_async(dispatch_get_main_queue(), ^{
            [exp fulfill];
        });
    });
    [self waitForExpectationsWithTimeout:2.0 handler:nil];
}

/// Enter text mode on dSelector, type text, and fire the action update timer.
/// Returns the interface controller for further assertions.
- (QSInterfaceController *)enterTextModeWithString:(NSString *)text {
    QSInterfaceController *i = [(QSController *)[NSApp delegate] interfaceController];
    XCTAssertNotNil(i);

    QSSearchObjectView *dSel = [i dSelector];

    // Enter text mode (equivalent to pressing '.')
    [dSel transmogrify:self];

    // Set text in the text editor to create a text QSObject
    if (text) {
        [[dSel textModeEditor] setString:text];
        [dSel setObjectValue:[QSObject objectWithString:text]];
    }

    // Force the action update timer to fire so actions populate immediately
    [i fireActionUpdateTimer];

    return i;
}

/**
 * End-to-end test: pressing Return in text mode should execute the action
 * immediately without beeping or moving focus to the 3rd pane.
 *
 * This deliberately does NOT call waitForAsyncUpdates before executeCommand:
 * to reproduce the race condition where updateIndirectObjects dispatches async
 * and executeCommand checks iSelector before the update completes.
 */
- (void)testTextModeReturnExecutesAction {
    QSInterfaceController *i = [self enterTextModeWithString:@"hello world"];

    // Do NOT wait for async updates -- this is the key to reproducing the race
    // The fix (run loop spin in executeCommand) should handle this.

    // Simulate pressing Return
    [i executeCommand:self];

    // If the bug is present, focus would have moved to iSelector (3rd pane)
    // because indirect objects hadn't been set yet.
    // With the fix, executeCommand waits for the async update to complete.
    NSResponder *firstResponder = [[i window] firstResponder];
    XCTAssertNotEqual(firstResponder, [i iSelector],
        @"Focus should not move to 3rd pane -- indirect objects should have been resolved before execution");
}

/**
 * Same flow as above but WITH waitForAsyncUpdates, verifying the baseline works.
 */
- (void)testTextModeReturnWithAsyncWaitExecutesAction {
    QSInterfaceController *i = [self enterTextModeWithString:@"hello world"];

    // Wait for async updates to fully complete
    [self waitForAsyncUpdates];

    // Simulate pressing Return
    [i executeCommand:self];

    // Focus should not be on the 3rd pane
    NSResponder *firstResponder = [[i window] firstResponder];
    XCTAssertNotEqual(firstResponder, [i iSelector],
        @"Focus should not move to 3rd pane after async updates completed");
}

/**
 * Verify that the indirect validity check doesn't cause a beep.
 * For a text mode action with argumentCount != 2, iSelector should not matter.
 */
- (void)testTextModeReturnDoesNotBeep {
    QSInterfaceController *i = [self enterTextModeWithString:@"test string"];

    // Wait for async updates
    [self waitForAsyncUpdates];

    // The default action for text (e.g. "Large Type") typically has argumentCount == 1,
    // so the indirect check should be skipped entirely.
    QSAction *action = [[i aSelector] objectValue];
    if (action && [action argumentCount] != 2) {
        // For single-argument actions, executeCommand should succeed without
        // any attempt to focus iSelector
        [i executeCommand:self];
        NSResponder *firstResponder = [[i window] firstResponder];
        XCTAssertNotEqual(firstResponder, [i iSelector],
            @"Single-argument action should not move focus to 3rd pane");
    }
}

/**
 * Verify that executeCommand: actually fires the action by listening for
 * QSCommandExecutedNotification. For a single-arg text action, execution
 * goes through performExecuteAction: synchronously (since QSGCDMainSync
 * runs inline on the main thread).
 */
- (void)testExecuteCommandFiresActionNotification {
    QSInterfaceController *i = [self enterTextModeWithString:@"hello world"];
    [self waitForAsyncUpdates];

    QSAction *action = [[i aSelector] objectValue];
    XCTAssertNotNil(action, @"Action should be populated after timer fire");

    // Text actions (e.g. Large Type) have argumentCount == 1, so execution
    // goes through the direct performExecuteAction: path (no completion block).
    // QSGCDMainSync runs the block inline since we're already on the main thread,
    // so the notification is posted synchronously before executeCommand: returns.
    __block BOOL notificationReceived = NO;
    id observer = [[NSNotificationCenter defaultCenter]
        addObserverForName:QSCommandExecutedNotification
                    object:nil
                     queue:nil
                usingBlock:^(NSNotification *notif) {
                    notificationReceived = YES;
                }];

    [i executeCommand:self];

    [[NSNotificationCenter defaultCenter] removeObserver:observer];
    XCTAssertTrue(notificationReceived,
        @"QSCommandExecutedNotification should fire when executeCommand: runs a single-arg action");
}

/**
 * Verify that executeCommand: fires the action even without waiting for
 * async indirect object updates. For single-arg actions this should always
 * succeed since they bypass the indirect update path entirely.
 */
- (void)testExecuteCommandFiresActionWithoutAsyncWait {
    QSInterfaceController *i = [self enterTextModeWithString:@"test"];

    // Deliberately do NOT call waitForAsyncUpdates.
    // Single-arg actions go through performExecuteAction: directly,
    // so the async indirect update is irrelevant.

    QSAction *action = [[i aSelector] objectValue];
    XCTAssertNotNil(action, @"Action should be populated after timer fire");

    __block BOOL notificationReceived = NO;
    id observer = [[NSNotificationCenter defaultCenter]
        addObserverForName:QSCommandExecutedNotification
                    object:nil
                     queue:nil
                usingBlock:^(NSNotification *notif) {
                    notificationReceived = YES;
                }];

    [i executeCommand:self];

    [[NSNotificationCenter defaultCenter] removeObserver:observer];
    XCTAssertTrue(notificationReceived,
        @"Single-arg action should fire immediately without waiting for async indirect updates");
}

/**
 * Verify that updateIndirectObjectsWithCompletion: actually invokes its
 * completion block after the async background→main dispatch completes.
 * This is the core mechanism of the race condition fix: executeCommand:
 * passes the rest of execution as a completion block so it runs only
 * after indirect objects are populated.
 */
//- (void)testCompletionBlockCalledAfterIndirectUpdate {
//    QSInterfaceController *i = [self enterTextModeWithString:@"hello"];
//    [self waitForAsyncUpdates];
//
//    XCTestExpectation *completionCalled = [self expectationWithDescription:@"completion block invoked"];
//
//    [i updateIndirectObjectsWithCompletion:^{
//        [completionCalled fulfill];
//    }];
//
//    [self waitForExpectationsWithTimeout:5.0 handler:nil];
//}

/**
 * Verify that for two-argument actions, executeCommand: defers execution
 * to the updateIndirectObjectsWithCompletion: completion block rather than
 * running it synchronously.
 *
 * This is the core of the race condition fix: without it, executeCommand:
 * runs performExecuteAction: synchronously, which checks [iSelector objectValue]
 * before the async indirect update has completed. With the fix, execution is
 * deferred to the completion block, which fires only after indirects are set.
 *
 * Detection: with the fix, QSCommandExecutedNotification is NOT posted before
 * executeCommand: returns (it's pending in the completion block on the main
 * queue). Without the fix, the notification fires synchronously inside
 * executeCommand:.
 */
- (void)testTwoArgExecutionDeferredToCompletionBlock {
    QSInterfaceController *i = [self enterTextModeWithString:@"hello world"];
    [self waitForAsyncUpdates];

    QSAction *action = [[i aSelector] objectValue];
    XCTAssertNotNil(action, @"Action should be populated after timer fire");

    // Save original values for cleanup
    NSInteger originalArgCount = [action argumentCount];
    id originalIndirectOptional = [[action actionDict] objectForKey:kActionIndirectOptional];

    // Force the action to appear as a 2-arg action with REQUIRED indirect.
    // argumentCount == 2 makes executeCommand: take the two-arg code path.
    // Removing indirectOptional (defaults to NO) makes the indirect required,
    // which triggers the deferred completion block path when iSelector is nil.
    [action setArgumentCount:2];
    [[action actionDict] removeObjectForKey:kActionIndirectOptional];

    // Track whether the notification fires synchronously (before executeCommand: returns)
    // vs asynchronously (in the completion block, after executeCommand: returns).
    __block BOOL notificationReceived = NO;

    id observer = [[NSNotificationCenter defaultCenter]
        addObserverForName:QSCommandExecutedNotification
                    object:nil
                     queue:nil
                usingBlock:^(NSNotification *notif) {
                    notificationReceived = YES;
                }];

    [i executeCommand:self];

    // Check IMMEDIATELY after executeCommand: returns, before spinning the run loop.
    // With the fix: indirect is required but missing (iSelector is nil), so execution
    // is deferred to the updateIndirectObjectsWithCompletion: callback → no notification yet.
    // Without the fix: execution ran synchronously inside executeCommand:.
    XCTAssertFalse(notificationReceived,
        @"For 2-arg actions with required indirect, execution must be deferred to the completion block. "
        @"Synchronous execution indicates the race condition fix is missing.");

    // Allow the async completion to drain so it doesn't interfere with other tests
    [self waitForAsyncUpdates];

    [[NSNotificationCenter defaultCenter] removeObserver:observer];

    // Restore original action state
    [action setArgumentCount:originalArgCount];
    if (originalIndirectOptional) {
        [[action actionDict] setObject:originalIndirectOptional forKey:kActionIndirectOptional];
    } else {
        [[action actionDict] removeObjectForKey:kActionIndirectOptional];
    }
}

/**
 * Regression test for the race condition introduced by making updateIndirectObjects
 * fully async (commit e10140de). When the user presses Return and the action requires
 * an indirect (argumentCount == 2), the async indirect update may not have completed.
 * executeCommand: should fetch indirects via completion block rather than beeping.
 *
 * Uses setObjectValue: directly (not keyDown:) to avoid catalog search dependencies.
 */
- (void)testExecuteCommandWaitsForIndirectsWhenMissing {
    QSInterfaceController *i = [(QSController *)[NSApp delegate] interfaceController];
    XCTAssertNotNil(i);

    // Set a file object directly in dSelector
    QSObject *fileObj = [QSObject fileObjectWithPath:@"/System"];
    [[i dSelector] setObjectValue:fileObj];
    XCTAssertNotNil([[i dSelector] objectValue]);

    // Populate actions directly (don't rely on timer — it may have been
    // invalidated by a previous test calling executeCommand:)
    [i updateActionsNow];
    XCTAssertNotNil([[i aSelector] objectValue]);

    // Set a 2-arg action (Open With). This triggers searchObjectChanged: which
    // calls updateIndirectObjects asynchronously (fire-and-forget).
    QSAction *openWithAction = [QSAction actionWithIdentifier:@"FileOpenWithAction"];
    XCTAssertNotNil(openWithAction, @"FileOpenWithAction must exist for this test");
    [[i aSelector] setObjectValue:openWithAction];

    // At this point, iSelector is likely empty because the async indirect update
    // hasn't completed yet. This is the exact race condition we're testing.

    // Listen for QSCommandExecutedNotification — posted after the action runs.
    // With the fix: executeCommand: detects the missing indirect, defers to the
    // completion block of updateIndirectObjectsWithCompletion:, which fetches
    // indirects on a background thread then executes on main. The notification
    // fires once execution completes, giving us a deterministic wait point.
    // Without the fix: executeCommand: would synchronously beep and focus iSelector.
    XCTestExpectation *commandExecuted = [self expectationWithDescription:@"command executed via deferred completion"];
    id observer = [[NSNotificationCenter defaultCenter]
        addObserverForName:QSCommandExecutedNotification
                    object:nil
                     queue:nil
                usingBlock:^(NSNotification *notif) {
                    [commandExecuted fulfill];
                }];

    [i executeCommand:self];

    // Wait for the command to actually execute (deterministic — no GCD timing hacks)
    [self waitForExpectationsWithTimeout:5.0 handler:nil];
    [[NSNotificationCenter defaultCenter] removeObserver:observer];

    // The first responder should NOT be iSelector — that would mean the bug occurred
    NSResponder *firstResponder = [[i window] firstResponder];
    XCTAssertNotEqual(firstResponder, [i iSelector],
        @"Focus should not have moved to iSelector — the indirect objects race condition was not handled");
}

/**
 * Regression test: executeCommand: must NOT unconditionally re-fetch indirect objects,
 * as that would overwrite user-entered content in the 3rd pane.
 *
 * Simulates: select file → choose "Open With" → select an app in 3rd pane → Return
 * The user's selection in the 3rd pane must be preserved, not overwritten.
 */
- (void)testExecuteCommandPreservesUserSelectedIndirect {
    QSInterfaceController *i = [(QSController *)[NSApp delegate] interfaceController];
    XCTAssertNotNil(i);

    // Set a file object in dSelector
    QSObject *fileObj = [QSObject fileObjectWithPath:@"/System"];
    [[i dSelector] setObjectValue:fileObj];
    XCTAssertNotNil([[i dSelector] objectValue]);

    // Populate actions directly (don't rely on timer state)
    [i updateActionsNow];

    // Set a 2-arg action
    QSAction *openWithAction = [QSAction actionWithIdentifier:@"FileOpenWithAction"];
    XCTAssertNotNil(openWithAction, @"FileOpenWithAction must exist for this test");
    [[i aSelector] setObjectValue:openWithAction];

    // Wait for the indirect objects to be fully populated
    XCTestExpectation *indirectsReady = [self expectationWithDescription:@"indirects populated"];
    [i updateIndirectObjectsWithCompletion:^{
        [indirectsReady fulfill];
    }];
    [self waitForExpectationsWithTimeout:5.0 handler:nil];

    // Now simulate the user selecting a specific app in the 3rd pane
    QSObject *userSelectedApp = [QSObject fileObjectWithPath:@"/Applications/Safari.app"];
    [[i iSelector] setObjectValue:userSelectedApp];
    XCTAssertNotNil([[i iSelector] objectValue], @"iSelector should have the user's selection");

    // Call executeCommand: — this should use the user's selection, NOT re-fetch
    [i executeCommand:self];

    // Wait for any async operations to settle
    [self waitForAsyncUpdates];

    // executeCommand: should NOT have moved focus to iSelector
    NSResponder *firstResponder = [[i window] firstResponder];
    XCTAssertNotEqual(firstResponder, [i iSelector],
        @"executeCommand: should have used the user's existing indirect selection, not re-fetched");
}

@end
